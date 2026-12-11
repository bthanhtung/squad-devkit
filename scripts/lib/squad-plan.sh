#!/usr/bin/env bash
# Plan files for the squad manager (see templates/devkit/plan.md.example).
# A plan is markdown with `## Heading` sections; headings match case-insensitively.
# Sourcing this file has no side effects.

# Inspect help rather than invoking unknown commands: older squad joins them as roles.
squad_supports() {
  [[ "${SQUAD_RUST_DISABLE:-0}" != 1 ]] || return 1
  command -v squad >/dev/null 2>&1 || return 1
  squad help 2>/dev/null | grep "^  squad $1 " >/dev/null
}

# Cache by binary path so switching PATH cannot reuse another binary's capabilities.
squad_supports_plan_v2() {
  [[ "${SQUAD_RUST_DISABLE:-0}" != 1 ]] || return 1
  local binary usage
  binary="$(command -v squad)" || return 1
  if [[ "${_SQUAD_PLAN_V2_BINARY:-}" != "$binary" ]]; then
    _SQUAD_PLAN_V2_BINARY="$binary"
    _SQUAD_PLAN_V2_SUPPORTED=0
    if squad_supports plan; then
      usage="$(squad plan 2>&1 || true)"
      [[ "$usage" != *append-approval* ]] || _SQUAD_PLAN_V2_SUPPORTED=1
    fi
  fi
  [[ "${_SQUAD_PLAN_V2_SUPPORTED:-0}" == 1 ]]
}

# Prints the body of the `## <name>` section (without its heading): plan_section <file> <name>.
plan_section() {
  awk -v name="$2" '
    BEGIN { name = tolower(name) }
    /^## / {
      heading = tolower($0)
      sub(/^## +/, "", heading)
      sub(/[ \t:]+$/, "", heading)
      inside = (heading == name)
      next
    }
    inside { print }
  ' "$1"
}

plan_has_section() {
  awk -v name="$2" '
    BEGIN { name = tolower(name) }
    /^## / {
      heading = tolower($0)
      sub(/^## +/, "", heading)
      sub(/[ \t:]+$/, "", heading)
      if (heading == name) found = 1
    }
    END { exit found ? 0 : 1 }
  ' "$1"
}

# Prints the value of a `- <Label>: value` bullet in the Triage section.
plan_triage_value() {
  plan_section "$1" Triage | awk -v label="$2" '
    BEGIN { label = tolower(label) }
    {
      line = $0
      sub(/^[ \t]*[-*][ \t]+/, "", line)
      key = tolower(substr(line, 1, index(line, ":") - 1))
      if (index(line, ":") > 0 && key == label) {
        value = substr(line, index(line, ":") + 1)
        sub(/^[ \t]+/, "", value)
        sub(/[ \t]+$/, "", value)
        print value
        exit
      }
    }'
}

# Prints the first word of a Triage value, lowercased, without trailing punctuation:
# `Moderate. text` -> moderate, `high — text` -> high.
plan_triage_level() {
  local word
  word="$(plan_triage_value "$1" "$2" | awk '{ print tolower($1) }')"
  while [[ "$word" == *[.,\;:\)—-] ]]; do
    word="${word%[.,\;:\)-]}"
    word="${word%—}"
  done
  printf '%s\n' "$word"
}

# Prints one line per missing item; returns 0 when the plan is valid.
plan_validate() {
  if squad_supports plan; then squad plan validate "$@"; return $?; fi
  local file="$1" missing=0 section label value body lowered
  if [[ ! -f "$file" ]]; then
    printf 'file not found: %s\n' "$file"
    return 1
  fi
  for section in Triage Goal Perspectives Tasks Acceptance; do
    if [[ "$section" == Perspectives && "$(plan_triage_level "$file" Risk)" == low && "$(plan_triage_level "$file" Complexity)" == low ]]; then
      continue
    fi
    if ! plan_has_section "$file" "$section"; then
      printf 'missing section: ## %s\n' "$section"
      missing=1
    fi
  done
  if plan_has_section "$file" Triage; then
    value="$(plan_triage_level "$file" Risk)"
    case "$value" in
      low|moderate|high) ;;
      *) printf 'missing triage line: - Risk: low|moderate|high\n'; missing=1 ;;
    esac
    value="$(plan_triage_level "$file" Complexity)"
    case "$value" in
      low|moderate|high) ;;
      *) printf 'missing triage line: - Complexity: low|moderate|high\n'; missing=1 ;;
    esac
    value="$(plan_triage_value "$file" squad-route)"
    if [[ -z "$value" ]]; then
      printf 'missing triage line: - squad-route: <route>\n'
      missing=1
    fi
  fi
  if plan_has_section "$file" Perspectives; then
    body="$(plan_section "$file" Perspectives | tr '[:upper:]' '[:lower:]')"
    for label in 'Principal engineer' 'Engineering manager' 'Technical lead' 'QA/QC' 'End user'; do
      lowered="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')"
      if [[ "$body" != *"$lowered"* ]]; then
        printf 'missing perspective: %s\n' "$label"
        missing=1
      fi
    done
  fi
  return "$missing"
}

# Prints the lowercased Triage value (low, moderate, high) or nothing: plan_field <file> risk|complexity.
plan_field() {
  local value
  case "$2" in
    risk) value="$(plan_triage_level "$1" Risk)" ;;
    complexity) value="$(plan_triage_level "$1" Complexity)" ;;
    *) return 0 ;;
  esac
  case "$value" in
    low|moderate|high) printf '%s\n' "$value" ;;
  esac
  return 0
}

# Returns 0 when the Approvals section holds `- <action>: <repo>`, `- <action>: *`
# or `- <action>: <absolute path>` equal to <repo_path> (both compared physically):
# plan_approves <file> <action> <repo> [<repo_path>].
plan_approves() {
  local file="$1" action="$2" repo="$3" repo_path="${4:-}" value
  [[ -f "$file" ]] || return 1
  if [[ -n "$repo_path" && -d "$repo_path" ]]; then
    repo_path="$(cd "$repo_path" && pwd -P)" || repo_path=""
  fi
  while IFS= read -r value; do
    case "$value" in
      '') ;;
      '*') return 0 ;;
      /*)
        [[ -n "$repo_path" ]] || continue
        [[ "$value" == / ]] || value="${value%/}"
        [[ "$value" == "$repo_path" ]] && return 0
        [[ -d "$value" && "$(cd "$value" && pwd -P)" == "$repo_path" ]] && return 0
        ;;
      *) [[ "$value" == "$repo" ]] && return 0 ;;
    esac
  done < <(plan_section "$file" Approvals | awk -v action="$action" '
    BEGIN { action = tolower(action) }
    {
      line = $0
      if (line !~ /^[ \t]*[-*][ \t]+/) next
      sub(/^[ \t]*[-*][ \t]+/, "", line)
      colon = index(line, ":")
      if (colon == 0) next
      if (tolower(substr(line, 1, colon - 1)) != action) next
      value = substr(line, colon + 1)
      sub(/^[ \t]+/, "", value)
      sub(/[ \t].*$/, "", value)
      sub(/—.*$/, "", value)
      print value
    }
  ')
  return 1
}

# Prints every plan (non-recursive) in a directory that approves the action,
# newest mtime first; returns 1 when none does:
# plan_list_approvals <dir> <action> <repo> [<repo_path>].
plan_list_approvals() {
  if squad_supports plan; then squad plan approves "$@"; return $?; fi
  local dir="$1" action="$2" repo="$3" repo_path="${4:-}" file status=1
  [[ -d "$dir" ]] || return 1
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    if plan_approves "$dir/$file" "$action" "$repo" "$repo_path"; then
      printf '%s\n' "$dir/$file"
      status=0
    fi
  done < <(cd "$dir" 2>/dev/null && ls -t -- *.md 2>/dev/null)
  return "$status"
}

# Prints the newest approving plan: plan_find_approval <dir> <action> <repo> [<repo_path>].
plan_find_approval() {
  local plans
  plans="$(plan_list_approvals "$@")" || return 1
  printf '%s\n' "${plans%%$'\n'*}"
}

# Prints the shared context sections (Goal, Findings, Decisions) from a plan file,
# plus an optional <plan-stem>.context.md companion file (bounded to
# SQUAD_WORKER_MAX_CONTEXT_BYTES, default 16384): plan_shared_context <file>.
plan_shared_context() {
  if squad_supports plan; then squad plan context "$@"; return $?; fi
  local file="$1" section body companion max_bytes="${SQUAD_WORKER_MAX_CONTEXT_BYTES:-16384}"
  [[ -f "$file" ]] || return 0
  for section in Goal Findings Decisions; do
    if plan_has_section "$file" "$section"; then
      body="$(plan_section "$file" "$section" | awk 'NF { found = 1 } found { print }')"
      if [[ -n "$body" ]]; then
        printf '### Plan %s\n%s\n\n' "$section" "$body"
      fi
    fi
  done
  companion="${file%.md}.context.md"
  if [[ "$companion" != "$file" && -f "$companion" && -s "$companion" ]]; then
    printf '### Shared Context (%s)\n' "$(basename "$companion")"
    python3 - "$companion" "$max_bytes" <<'PYTHON'
import sys
with open(sys.argv[1], 'rb') as source:
    text = source.read().decode('utf-8', errors='replace')
limit = int(sys.argv[2])
if limit < 0:
    raise ValueError('context byte limit must be nonnegative')
sys.stdout.buffer.write(text.encode('utf-8')[:limit].decode('utf-8', errors='ignore').encode('utf-8'))
PYTHON
    local status=$?
    [[ "$status" == 0 ]] || return "$status"
    printf '\n\n'
  fi
  return 0
}

# Adds a bullet to the end of the Approvals section, creating the section at the
# end of the file when missing: plan_append_approval <file> <bullet line>.
# Only a single override bullet is accepted (status 2 otherwise), so
# a reason cannot smuggle in another approval. The entry reaches awk through the
# environment: `awk -v` would turn a typed `\n` into a real newline.
plan_append_approval() {
  if squad_supports_plan_v2; then squad plan append-approval "$@"; return $?; fi
  local file="$1" line="$2" tmp
  case "$line" in
    *$'\n'* | *$'\r'*) return 2 ;;
    '- review-override: '?* | '- plan-review-override: '?*) ;;
    *) return 2 ;;
  esac
  if ! plan_has_section "$file" Approvals; then
    {
      [[ ! -s "$file" ]] || printf '\n'
      printf '## Approvals\n%s\n' "$line"
    } >>"$file"
    return 0
  fi
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  # Copy the plan's mode and timestamps first: mktemp creates the file as 0600.
  cp -p "$file" "$tmp" || { rm -f "$tmp"; return 1; }
  if ENTRY="$line" awk '
    function flush() {
      if (inside && !done) { print ENVIRON["ENTRY"]; printf "%s", blanks; done = 1 }
      blanks = ""
    }
    /^## / {
      heading = tolower($0)
      sub(/^## +/, "", heading)
      sub(/[ \t:]+$/, "", heading)
      flush()
      inside = (heading == "approvals" && !done)
      print
      next
    }
    inside && /^[ \t]*$/ { blanks = blanks $0 "\n"; next }
    inside { printf "%s", blanks; blanks = ""; print; next }
    { print }
    END { flush() }
  ' "$file" >"$tmp"; then
    mv -f "$tmp" "$file" && return 0
  fi
  rm -f "$tmp"
  return 1
}

# Best effort secondary storage: the atomic status file remains authoritative.
squad_record_status() {
  squad_supports run || return 0
  local file="$1" directory workspace
  directory="$(cd "$(dirname "$file")" && pwd -P)" || return 0
  workspace="$(dirname "$(dirname "$directory")")"
  [[ -d "$workspace/.squad" ]] || return 0
  if ! squad run record --workspace "$workspace" --status-file "$directory/$(basename "$file")"; then
    printf 'squad-worker: could not index status in SQLite: %s\n' "$file" >&2
  fi
  return 0
}

# Exact IDs in top-level bullets or ### headings; nested lines belong to the entry.
# Prints the task body only when exactly one nonempty entry matches.
plan_task() {
  if squad_supports_plan_v2; then squad plan task "$@"; return $?; fi
  plan_section "$1" Tasks | TASK_ID="$2" awk '
    /^- / || /^### / {
      line = $0
      sub(/^(- |### )/, "", line)
      id = line
      sub(/[ \t:(].*$/, "", id)
      inside = (id == ENVIRON["TASK_ID"])
      if (inside) {
        matches++
        sub(/^[^ \t:(]+[ \t]*/, "", line)
        sub(/^\([^)]*\)[ \t]*/, "", line)
        sub(/^:[ \t]*/, "", line)
        body = body line "\n"
        if (line ~ /[^ \t]/) nonempty = 1
      }
      next
    }
    inside {
      body = body $0 "\n"
      if ($0 ~ /[^ \t]/) nonempty = 1
    }
    END {
      if (matches != 1 || !nonempty) exit 1
      printf "%s", body
    }
  '
}

# The complete entry, including routing metadata, is the DAG run identity.
plan_task_entry() {
  if squad_supports_plan_v2; then squad plan task-entry "$@"; return $?; fi
  plan_section "$1" Tasks | TASK_ID="$2" awk '
    /^- / || /^### / {
      line=$0; sub(/^(- |### )/, "", line)
      sub(/[ \t:(].*$/, "", line)
      inside=(line == ENVIRON["TASK_ID"])
      if (inside) matches++
    }
    inside { body = body $0 "\n" }
    END { if (matches != 1) exit 1; printf "%s", body }
  '
}

# ---------------------------------------------------------------- plan bundles
# A bundle lives in <workspace>/.squad/plans/<slug>/: plan.md, briefs/,
# subplans/, evidence/, ledger.tsv (tab separated) and the generated INDEX.md /
# handoff.md. squad-devkit.sh uses it for `squad-devkit plan ...`; squad-worker.sh
# writes the ledger, briefs, sub-plans and evidence, and resolves the current
# bundle per manager.

# Workspace = the squad workspace, same rules as squad-worker.sh, but a directory
# without .squad/ is still usable to create the first bundle.
squad_plan_workspace() {
  if [[ -n "${SQUAD_DEVKIT_WORKSPACE:-}" && -d "$SQUAD_DEVKIT_WORKSPACE/.squad" ]]; then
    printf '%s\n' "$SQUAD_DEVKIT_WORKSPACE"
    return 0
  fi
  local directory="$PWD"
  while [[ ! -d "$directory/.squad" && "$directory" != / ]]; do
    directory="$(dirname "$directory")"
  done
  [[ -d "$directory/.squad" ]] || directory="$PWD"
  printf '%s\n' "$directory"
}

squad_plan_die() {
  local message="$1" code="${2:-1}"
  printf '%s\n' "$message" >&2
  exit "$code"
}

squad_plan_valid_slug() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]]
}

# Current bundle: <workspace>/.squad/plans/.current-<SQUAD_MANAGER_ID>, or plain
# .current when the id is unset or unsafe (single-manager and ad-hoc shells).
# The manager launcher exports the id; its workers inherit it.
squad_plan_current_path() {
  local manager="${SQUAD_MANAGER_ID:-}"
  if [[ "$manager" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
    printf '%s\n' "$1/.squad/plans/.current-$manager"
    return 0
  fi
  printf '%s\n' "$1/.squad/plans/.current"
}

# Print the current slug, or return 1 when none is set or it is invalid.
squad_plan_current() {
  local workspace="$1" file slug=''
  file="$(squad_plan_current_path "$workspace")"
  if [[ -f "$file" ]]; then
    IFS= read -r slug <"$file" || true
    slug="${slug%$'\r'}"
  fi
  if [[ -z "$slug" ]] || ! squad_plan_valid_slug "$slug"; then
    return 1
  fi
  printf '%s\n' "$slug"
}

# `plan current`: the slug, or "(none)".
squad_plan_current_print() {
  local workspace="$1" slug
  if slug="$(squad_plan_current "$workspace")"; then
    printf '%s\n' "$slug"
  else
    printf '(none)\n'
  fi
}

# `plan use <slug>` (the bundle must exist) or `plan use --clear`.
squad_plan_use() {
  local workspace="$1" slug="$2" file
  file="$(squad_plan_current_path "$workspace")"
  if [[ "$slug" == '--clear' ]]; then
    rm -f "$file"
    return 0
  fi
  squad_plan_valid_slug "$slug" || squad_plan_die "Invalid plan slug: $slug" 2
  [[ -d "$workspace/.squad/plans/$slug" ]] || squad_plan_die "Plan not found: $slug" 2
  mkdir -p "$workspace/.squad/plans"
  printf '%s\n' "$slug" >"$file"
}

# Redact credential-looking values before handoff text leaves the machine.
# Specific key shapes run first: the generic keyword pattern would otherwise
# swallow only the "Bearer" word and leave the token behind. PEM blocks span
# lines, hence -0777.
squad_plan_redact() {
  perl -0777 -pe 's/\b(Basic|Bearer|Token)\s+[A-Za-z0-9+\/=._-]{8,}/[redacted]/g; s/AIza[0-9A-Za-z_-]{30,}/[redacted]/g; s/ol_api_[A-Za-z0-9]+/[redacted]/g; s/sk-[A-Za-z0-9_-]{16,}/[redacted]/g; s/AKIA[0-9A-Z]{16}/[redacted]/g; s/gh[pousr]_[A-Za-z0-9]{20,}/[redacted]/g; s/glpat-[A-Za-z0-9_-]{20,}/[redacted]/g; s/xox[abprs]-[A-Za-z0-9-]{10,}/[redacted]/g; s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/[redacted]/g; s{(://[^/@\s:]+:)[^/@\s]+@}{${1}[redacted]@}g; s/-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----/[redacted private key]/gs; s/(?:token|secret|password|api[_-]?key|authorization)["\x27:= ]+[^\s"\x27]{6,}/[redacted]/ig'
}

# Per-worker latest run row (status completed|failed|stopped) and the merge,
# discard or no-change status after it, in ledger order of first appearance.
# Prints TSV lines: row/worker fields, runs count, cost, failures.
squad_plan_ledger_summary() {
  awk -F '\t' '
    NR == 1 { next }
    !($2 in seen) { seen[$2] = 1; order[++count] = $2 }
    $7 ~ /^(completed|failed|stopped)$/ {
      run[$2] = $3
      engine[$2] = $4
      model[$2] = $5
      status[$2] = $7
      cost[$2] = $8
      files[$2] = $9
      evidence[$2] = $10
      if (!($2 in merged)) merged[$2] = "pending"
      has[$2] = 1
      runs++
      value = $8
      sub(/^\$/, "", value)
      if (value ~ /^[0-9]+([.][0-9]+)?$/) total += value
    }
    $7 ~ /^(merged|merged-conflicts|discarded|no-changes)$/ { merged[$2] = $7; mergeSeen[$2] = 1 }
    END {
      failed = ""
      for (i = 1; i <= count; i++) {
        worker = order[i]
        if (!(worker in has) && !(worker in merged)) continue
        eng = (worker in engine ? engine[worker] : "-")
        mdl = (worker in model ? model[worker] : "-")
        if (mdl == "" || mdl == "-") engmodel = (eng == "-" ? "-/-" : eng)
        else engmodel = eng "/" mdl
        mrg = (worker in merged ? merged[worker] : "-")
        # A completed run that changed no files needs no merge row.
        if (mrg == "pending" && (worker in has) && status[worker] == "completed" && files[worker] == "0" && !(worker in mergeSeen)) mrg = "-"
        printf "row\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", worker, (worker in run ? run[worker] : "-"), engmodel, (worker in status ? status[worker] : "-"), (worker in cost ? cost[worker] : "-"), (worker in files ? files[worker] : "-"), mrg, (worker in evidence ? evidence[worker] : "-")
        if (!(worker in has)) {
          if (mrg == "merged-conflicts") failed = failed (failed == "" ? "" : ", ") worker
        } else if (status[worker] != "completed" || mrg == "pending" || mrg == "merged-conflicts") {
          failed = failed (failed == "" ? "" : ", ") worker
        }
      }
      printf "runs\t%d\n", runs
      printf "cost\t%.2f\n", total
      printf "failed\t%s\n", failed
    }
  ' "$1"
}

# Unique run ids from run rows, in ledger order.
squad_plan_run_order() {
  awk -F '\t' '
    NR == 1 { next }
    $7 ~ /^(completed|failed|stopped)$/ && !seen[$3]++ { print $3 }
  ' "$1"
}

# Drop a "## Links" section: local paths are useless in a handoff.
squad_plan_without_links() {
  awk '
    /^## Links[[:space:]]*$/ { skip = 1; next }
    skip && /^## / { skip = 0 }
    !skip
  ' "$1"
}

squad_plan_new() {
  local workspace="$1" slug="${2:-}" title="${3:-}" dir
  [[ -n "$slug" ]] || squad_plan_die 'Usage: plan new <slug> [title]' 2
  squad_plan_valid_slug "$slug" || squad_plan_die "Invalid plan slug: $slug" 2
  dir="$workspace/.squad/plans/$slug"
  [[ ! -e "$dir/plan.md" ]] || squad_plan_die "Plan already exists: $dir/plan.md"
  mkdir -p "$dir/briefs" "$dir/subplans" "$dir/evidence"
  printf '# %s\n\n## Triage\n\n## Goal\n\n## Findings\n\n## Decisions\n\n## Tasks\n\n## Acceptance\n\n## Open questions\n' \
    "${title:-$slug}" >"$dir/plan.md"
  printf '%s\n' "$dir/plan.md"
}

# One TSV line per bundle, newest first: slug, runs, last status, last ts.
squad_plan_list() {
  local workspace="$1" dir slug runs last_status last_ts stamp
  for dir in "$workspace"/.squad/plans/*; do
    [[ -d "$dir" ]] || continue
    slug="$(basename "$dir")"
    # Archive of loose legacy files (plan tidy); not a plan bundle.
    [[ "$slug" != 'archive' ]] || continue
    runs=0
    last_status='-'
    last_ts='-'
    if [[ -f "$dir/ledger.tsv" ]]; then
      read -r runs last_status last_ts < <(awk -F '\t' '
        NR == 1 { next }
        $7 ~ /^(completed|failed|stopped)$/ { runs++ }
        { last_status = $7; last_ts = $1 }
        END { printf "%d\t%s\t%s\n", runs, (last_status == "" ? "-" : last_status), (last_ts == "" ? "-" : last_ts) }
      ' "$dir/ledger.tsv")
    fi
    stamp="$(squad_plan_mtime "$dir")"
    printf '%s\t%s\t%s\t%s\t%s\n' "$stamp" "$slug" "$runs" "$last_status" "$last_ts"
  done | sort -rn | cut -f2-
}

# Portable mtime in epoch seconds: GNU stat, then BSD stat.
squad_plan_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || printf '0'
}

# Portable epoch -> YYYY-MM: BSD date, then GNU date.
squad_plan_month() {
  local epoch="$1"
  date -r "$epoch" '+%Y-%m' 2>/dev/null || date -d "@$epoch" '+%Y-%m' 2>/dev/null
}

# Destination for a loose file: keep the name, suffix -1, -2, ... on a clash.
squad_plan_archive_path() {
  local dir="$1" name="$2"
  local stem="$name" ext='' candidate i=0
  if [[ "$name" == *.* ]]; then
    stem="${name%.*}"
    ext=".${name##*.}"
  fi
  candidate="$dir/$name"
  while [[ -e "$candidate" || -L "$candidate" ]]; do
    i=$((i + 1))
    candidate="$dir/$stem-$i$ext"
  done
  printf '%s\n' "$candidate"
}

# `plan tidy [--dry-run] [--days N]`: move loose legacy files (regular files
# directly in .squad/plans/, not dotfiles or symlinks) into
# archive/<YYYY-MM of mtime>/. Plan bundles (directories) are never touched.
squad_plan_tidy() {
  local workspace="$1"
  shift
  local dry_run=0 days=0 now cutoff plans file name mtime month dir target count=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry_run=1 ;;
      --days)
        [[ $# -ge 2 ]] || squad_plan_die 'Usage: plan tidy [--dry-run] [--days N]' 2
        days="$2"
        shift
        ;;
      *) squad_plan_die "Unknown option: $1" 2 ;;
    esac
    shift
  done
  [[ "$days" =~ ^[0-9]+$ ]] || squad_plan_die "Invalid --days value: $days" 2
  plans="$workspace/.squad/plans"
  now="$(date +%s)"
  cutoff=$((now - days * 86400))
  for file in "$plans"/*; do
    # Globs skip dotfiles; -f follows symlinks, so reject them explicitly.
    [[ -f "$file" && ! -L "$file" ]] || continue
    name="$(basename "$file")"
    mtime="$(squad_plan_mtime "$file")"
    ((mtime <= cutoff)) || continue
    month="$(squad_plan_month "$mtime")"
    [[ -n "$month" ]] || continue
    if ((dry_run)); then
      printf 'would move %s -> archive/%s/\n' "$name" "$month"
    else
      dir="$plans/archive/$month"
      mkdir -p "$dir"
      target="$(squad_plan_archive_path "$dir" "$name")"
      mv -- "$file" "$target"
    fi
    count=$((count + 1))
  done
  if ((dry_run)); then
    printf 'Would move %d files to .squad/plans/archive/\n' "$count"
  else
    printf 'Moved %d files to .squad/plans/archive/\n' "$count"
  fi
}

squad_plan_status() {
  local slug="$1" workspace="$2" dir summary runs cost failed subplans file
  dir="$workspace/.squad/plans/$slug"
  [[ -d "$dir" ]] || squad_plan_die "Plan not found: $slug"
  if [[ -f "$dir/ledger.tsv" ]]; then
    summary="$(squad_plan_ledger_summary "$dir/ledger.tsv")"
  else
    summary=$'runs\t0\ncost\t0.00\nfailed\t'
  fi
  runs="$(awk -F '\t' '$1 == "runs" { print $2 }' <<<"$summary")"
  cost="$(awk -F '\t' '$1 == "cost" { print $2 }' <<<"$summary")"
  failed="$(awk -F '\t' '$1 == "failed" { print $2 }' <<<"$summary")"
  subplans=''
  for file in "$dir"/subplans/*.md; do
    [[ -f "$file" ]] || continue
    subplans+="- $(basename "$file")"$'\n'
  done

  {
    printf 'Plan status: %s\n\n' "$slug"
    printf 'Worker\tRun\tEngine/model\tStatus\tCost\tFiles\tMerged\tEvidence\n'
    awk -F '\t' '$1 == "row" { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2, $3, $4, $5, $6, $7, $8, $9 }' <<<"$summary"
  } | column -t -s $'\t'
  printf '\nRuns: %s\nCost: $%s\nFailed/not merged: %s\n' "$runs" "$cost" "${failed:-none}"
  if [[ -n "$subplans" ]]; then
    printf '\nSub-plans:\n%b' "$subplans"
  fi

  {
    printf '# Plan status: %s\n\n' "$slug"
    printf '| Worker | Run | Engine/model | Status | Cost | Files | Merged | Evidence |\n'
    printf '|---|---|---|---|---:|---|---|---|\n'
    awk -F '\t' '$1 == "row" { printf "| %s | %s | %s | %s | %s | %s | %s | %s |\n", $2, $3, $4, $5, $6, $7, $8, $9 }' <<<"$summary"
    printf '\nRuns: %s\nCost: $%s\nFailed/not merged: %s\n' "$runs" "$cost" "${failed:-none}"
    if [[ -n "$subplans" ]]; then
      printf '\nSub-plans:\n%b' "$subplans"
    fi
  } >"$dir/INDEX.md"
}

# Writes <bundle>/handoff.md: the plan, the index, and every run's sub-plan and
# evidence, with local paths dropped and credentials redacted. No network.
squad_plan_handoff() {
  local workspace="$1" slug="$2" dir title run
  dir="$workspace/.squad/plans/$slug"
  [[ -f "$dir/plan.md" ]] || squad_plan_die "Plan not found: $slug"
  squad_plan_status "$slug" "$workspace" >/dev/null
  title="$(sed -n '1s/^# //p' "$dir/plan.md")"

  {
    printf '# Squad handoff: %s\n\nGenerated: %s\n\n' "$title" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    cat "$dir/plan.md"
    printf '\n## Index\n\n'
    cat "$dir/INDEX.md"
    if [[ -f "$dir/ledger.tsv" ]]; then
      while IFS= read -r run; do
        printf '\n### %s\n\n' "$run"
        if [[ -f "$dir/subplans/$run.md" ]]; then
          cat "$dir/subplans/$run.md"
        fi
        if [[ -f "$dir/evidence/$run.md" ]]; then
          squad_plan_without_links "$dir/evidence/$run.md" | awk '!/^- (Worktree|Patch):/'
        fi
      done < <(squad_plan_run_order "$dir/ledger.tsv")
    fi
  } | squad_plan_redact >"$dir/handoff.md"

  printf 'Handoff: %s\n' "$dir/handoff.md"
}

squad_plan_main() {
  local workspace subcommand slug
  workspace="$(squad_plan_workspace)"
  subcommand="${1:-}"
  if [[ $# -gt 0 ]]; then
    shift
  fi
  case "$subcommand" in
    new) squad_plan_new "$workspace" "$@" ;;
    list) squad_plan_list "$workspace" ;;
    tidy) squad_plan_tidy "$workspace" "$@" ;;
    use)
      [[ $# -eq 1 ]] || squad_plan_die 'Usage: plan use <slug>|--clear' 2
      squad_plan_use "$workspace" "$1"
      ;;
    current)
      [[ $# -eq 0 ]] || squad_plan_die 'Usage: plan current' 2
      squad_plan_current_print "$workspace"
      ;;
    status)
      [[ $# -le 1 ]] || squad_plan_die 'Usage: plan status [slug]' 2
      if [[ $# -eq 1 ]]; then
        slug="$1"
      else
        slug="$(squad_plan_current "$workspace")" || squad_plan_die 'No plan given and no current plan' 2
      fi
      squad_plan_valid_slug "$slug" || squad_plan_die "Invalid plan slug: $slug" 2
      squad_plan_status "$slug" "$workspace"
      ;;
    handoff)
      [[ $# -le 1 ]] || squad_plan_die 'Usage: plan handoff [slug]' 2
      if [[ $# -eq 1 ]]; then
        slug="$1"
      else
        slug="$(squad_plan_current "$workspace")" || squad_plan_die 'No plan given and no current plan' 2
      fi
      squad_plan_valid_slug "$slug" || squad_plan_die "Invalid plan slug: $slug" 2
      squad_plan_handoff "$workspace" "$slug"
      ;;
    *)
      squad_plan_die 'Usage: squad-devkit plan new|list|use|current|status|tidy|handoff' 2
      ;;
  esac
}
