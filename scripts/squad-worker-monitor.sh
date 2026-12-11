#!/usr/bin/env bash
set -euo pipefail

monitor_orca_closed=0
close_orca_pane_on_exit() {
  (( monitor_orca_closed == 0 )) && [[ "${SQUAD_ORCA_CLOSE_ON_EXIT:-0}" == 1 ]] || return 0
  monitor_orca_closed=1
  if ! declare -F squad_panes_orca_close_self >/dev/null 2>&1; then
    local source_file="${BASH_SOURCE[0]}" source_dir link_target monitor_script_dir
    while [[ -L "$source_file" ]]; do
      source_dir="$(cd -P "$(dirname "$source_file")" && pwd)"
      link_target="$(readlink "$source_file")"
      if [[ "$link_target" == /* ]]; then source_file="$link_target"; else source_file="$source_dir/$link_target"; fi
    done
    monitor_script_dir="$(cd -P "$(dirname "$source_file")" && pwd)"
    source "$monitor_script_dir/lib/squad-panes.sh"
  fi
  squad_panes_orca_close_self
}

usage() {
  cat <<'EOF'
Usage: squad-worker-monitor <status-file> [--once]
       squad-worker-monitor --all [directory] [--once]
       squad-worker-monitor --savings [workspace] [--text]

Show one squad-worker run live: state, elapsed time, commands or tool calls,
failures, changed files, tokens, and recent activity. squad-worker opens this
in a split pane next to the manager. With --all, show a table of every run in
.squad/workers (or the given directory), refreshed every two seconds.
--once prints a single frame and exits. --savings prints a one-line status
label as JSON for claude-hud --extra-cmd (plain text with --text): running
workers and the tokens that workers on other engines processed instead of
Claude (since SQUAD_DEVKIT_SESSION_START when set).

Environment: SQUAD_WORKER_PANE_LINGER=N closes a finished run's pane after N
seconds (default: 15; 0 closes at once and -1 waits for Enter, and any key
closes during the countdown). SQUAD_WORKER_PANE_HOLD is the older name for the
same setting. NO_COLOR (any value) turns colour off;
TERM=dumb also turns off cursor movement. SQUAD_ASCII=1 draws with ASCII only,
which is also the default when the locale is not UTF-8.
EOF
}

status_file=""
all=0
all_directory=""
once=0
savings=0
text=0
while (( $# > 0 )); do
  case "$1" in
    --all) all=1 ;;
    --savings) savings=1; all=1 ;;
    --text) text=1 ;;
    --once) once=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if (( all == 1 )); then
        all_directory="$1"
      else
        status_file="$1"
      fi
      ;;
  esac
  shift
done

source_file="${BASH_SOURCE[0]}"
while [[ -L "$source_file" ]]; do
  source_directory="$(cd "$(dirname "$source_file")" && pwd)"
  link_target="$(readlink "$source_file")"
  if [[ "$link_target" == /* ]]; then source_file="$link_target"
  else source_file="$source_directory/$link_target"; fi
done
source "$(cd "$(dirname "$source_file")" && pwd)/lib/squad-jq.sh"
source "$(cd "$(dirname "$source_file")" && pwd)/lib/squad-worker-model.sh"
# shellcheck source=lib/squad-plan.sh
source "$(cd "$(dirname "$source_file")" && pwd)/lib/squad-plan.sh"

# shellcheck source=lib/squad-log-summary.sh
source "$(cd "$(dirname "$source_file")" && pwd)/lib/squad-log-summary.sh"

status_get() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

# The recorded state, or "lost" when a run still marked running has no process.
effective_state() {
  local state pid
  state="$(status_get "$1" state)"
  pid="$(status_get "$1" pid)"
  if [[ "$state" == running && -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
    state=lost
  fi
  printf '%s' "$state"
}

human_count() {
  local value="${1:-0}"
  if (( value >= 1000000 )); then
    printf '%d.%dM' $(( value / 1000000 )) $(( value % 1000000 / 100000 ))
  elif (( value >= 1000 )); then
    printf '%dk' $(( value / 1000 ))
  else
    printf '%d' "$value"
  fi
}

format_duration() {
  local seconds="$1"
  if (( seconds >= 3600 )); then
    printf '%dh%02dm' $((seconds / 3600)) $((seconds % 3600 / 60))
  else
    printf '%02d:%02d' $((seconds / 60)) $((seconds % 60))
  fi
}

format_count() {
  local digits="$1"
  local grouped=""
  while (( ${#digits} > 3 )); do
    grouped=",${digits: -3}$grouped"
    digits="${digits:0:${#digits}-3}"
  done
  printf '%s%s' "$digits" "$grouped"
}

elapsed_seconds() {
  local started finished
  started="$(status_get "$1" started)"
  finished="$(status_get "$1" finished)"
  [[ -n "$started" ]] || { printf '0'; return; }
  printf '%d' $(( ${finished:-$(date +%s)} - started ))
}

# Live output on a terminal may move the cursor; TERM=dumb (or no TERM) may not.
interactive=0 dumb=0
[[ -t 1 ]] && (( once == 0 )) && interactive=1
[[ -z "${TERM:-}" || "$TERM" == dumb ]] && dumb=1
# Styles only on a capable terminal, and never with NO_COLOR.
if (( interactive == 1 && dumb == 0 )) && [[ -z "${NO_COLOR:-}" ]]; then
  bold=$'\033[1m' dim=$'\033[2m' green=$'\033[32m' red=$'\033[31m'
  yellow=$'\033[33m' cyan=$'\033[36m' reset=$'\033[0m'
else
  bold='' dim='' green='' red='' yellow='' cyan='' reset=''
fi
clear_line=''
(( interactive == 1 && dumb == 0 )) && clear_line=$'\r\033[K'

# ASCII glyphs when the locale cannot show UTF-8 (or SQUAD_ASCII=1).
ascii=0
if [[ "${SQUAD_ASCII:-}" == 1 ]]; then
  ascii=1
else
  case "$(locale charmap 2>/dev/null || true)" in
    [Uu][Tt][Ff]-8|[Uu][Tt][Ff]8) ;;
    *) ascii=1 ;;
  esac
fi
if (( ascii == 1 )); then
  g_ok=v g_fail=x g_run='*' g_stop='#' g_rule='-' g_dot='|' g_ellipsis='...' ellipsis_width=3
else
  g_ok='✓' g_fail='✗' g_run='●' g_stop='■' g_rule='─' g_dot='·' g_ellipsis='…' ellipsis_width=1
fi

# Sets columns (the pane width) and line_width (one less, so a full line never
# makes the terminal wrap early).
update_width() {
  columns="${COLUMNS:-}"
  [[ "$columns" =~ ^[1-9][0-9]{0,3}$ ]] || columns="$(tput cols 2>/dev/null || true)"
  [[ "$columns" =~ ^[1-9][0-9]{0,3}$ ]] || columns=80
  line_width=$(( columns > 1 ? columns - 1 : 1 ))
}
columns=80 line_width=79
update_width

# The ASCII stand-in for a code point (empty for a combining mark).
ascii_glyph() {
  case "$1" in
    10003|10004) REPLY=v ;;                  # ✓ ✔
    10007|10008) REPLY=x ;;                  # ✗ ✘
    9881|9679|8226) REPLY='*' ;;             # ⚙ ● •
    8594|187|8627|8250) REPLY='>' ;;         # → » ↳ ›
    8592|171|8249) REPLY='<' ;;              # ← « ‹
    8593) REPLY='^' ;;                       # ↑
    8595) REPLY=v ;;                         # ↓
    9998) REPLY='~' ;;                       # ✎
    8230) REPLY='...' ;;                     # …
    9632|9608|9619) REPLY='#' ;;             # ■ █ ▓
    9617|9618) REPLY='.' ;;                  # ░ ▒
    9472|9473|8211|8212|8722) REPLY='-' ;;   # ─ ━ – — −
    9474|9475|183) REPLY='|' ;;              # │ ┃ ·
    8216|8217) REPLY="'" ;;
    8220|8221) REPLY='"' ;;
    160) REPLY=' ' ;;
    *) if (( $1 >= 768 && $1 <= 879 )); then REPLY=''; else REPLY='?'; fi ;;
  esac
}

# Terminal columns a code point takes: 0 for combining marks and zero-width
# characters, 2 for East Asian wide characters and emoji, otherwise 1.
char_columns() {
  local code="$1"
  if (( (code >= 768 && code <= 879) || (code >= 6832 && code <= 6911) || (code >= 7616 && code <= 7679)
    || (code >= 8203 && code <= 8207) || (code >= 8400 && code <= 8447) || (code >= 65024 && code <= 65039)
    || (code >= 65056 && code <= 65071) )); then
    REPLY=0
  elif (( (code >= 4352 && code <= 4447) || code == 8986 || code == 8987 || (code >= 9193 && code <= 9203)
    || code == 9725 || code == 9726 || code == 9748 || code == 9749 || (code >= 9800 && code <= 9811)
    || code == 9855 || code == 9875 || code == 9889 || code == 9898 || code == 9899 || code == 9917
    || code == 9918 || code == 9924 || code == 9925 || code == 9934 || code == 9940 || code == 9962
    || (code >= 9970 && code <= 9981) || code == 9989 || code == 9994 || code == 9995 || code == 10024
    || code == 10060 || code == 10062 || (code >= 10067 && code <= 10071) || (code >= 10133 && code <= 10135)
    || code == 10160 || code == 10175 || code == 11035 || code == 11036 || code == 11088 || code == 11093
    || (code >= 11904 && code <= 42191) || (code >= 44032 && code <= 55203) || (code >= 63744 && code <= 64255)
    || (code >= 65072 && code <= 65103) || (code >= 65280 && code <= 65376) || (code >= 65504 && code <= 65510)
    || (code >= 126976 && code <= 129791) || (code >= 131072 && code <= 262141) )); then
    REPLY=2
  else
    REPLY=1
  fi
}

# Cuts $1 to $2 terminal columns, ending with an ellipsis when it cuts. Sets
# REPLY to the text and REPLY_WIDTH to its width. Works on bytes (bash 3.2 has
# no code point access), drops control characters, turns tabs into spaces, and
# in ASCII mode replaces every non-ASCII character with an ASCII stand-in.
fit_text() {
  local text="${1//$'\t'/ }" limit="$2" LC_ALL=C
  local room suffix="" suffix_width=0 length index=0 next byte code count piece piece_width
  local out="" width=0 cut="" cut_width=0 cut_set=0
  if (( limit > ellipsis_width )); then
    room=$(( limit - ellipsis_width )) suffix="$g_ellipsis" suffix_width=$ellipsis_width
  else
    room=$(( limit > 0 ? limit : 0 ))
  fi
  if [[ "$text" != *[![:print:]]* ]]; then
    if (( ${#text} <= limit )); then REPLY="$text"; REPLY_WIDTH=${#text}; return 0; fi
    REPLY="${text:0:room}$suffix"
    REPLY_WIDTH=$(( room + suffix_width ))
    return 0
  fi
  length=${#text}
  while (( index < length )); do
    printf -v byte '%d' "'${text:index:1}"
    (( byte >= 0 )) || byte=$(( byte + 256 ))
    if (( byte < 128 )); then count=1 code=$byte
    elif (( byte >= 240 )); then count=4 code=$(( byte & 7 ))
    elif (( byte >= 224 )); then count=3 code=$(( byte & 15 ))
    elif (( byte >= 192 )); then count=2 code=$(( byte & 31 ))
    else count=1 code=65533
    fi
    for (( next = 1; next < count; next++ )); do
      printf -v byte '%d' "'${text:index+next:1}"
      (( byte >= 0 )) || byte=$(( byte + 256 ))
      if (( byte < 128 || byte >= 192 )); then count=$next code=65533; break; fi
      code=$(( (code << 6) | (byte & 63) ))
    done
    piece="${text:index:count}"
    index=$(( index + count ))
    if (( code < 32 || code == 127 )); then
      continue
    elif (( code < 128 )); then
      piece_width=1
    elif (( ascii == 1 )); then
      ascii_glyph "$code"; piece="$REPLY" piece_width=${#REPLY}
    elif (( code == 65533 )); then
      piece='?' piece_width=1
    else
      char_columns "$code"; piece_width=$REPLY
    fi
    if (( cut_set == 0 && width + piece_width > room )); then cut="$out" cut_width=$width cut_set=1; fi
    out+="$piece"
    width=$(( width + piece_width ))
    if (( width > limit )); then
      REPLY="$cut$suffix"
      REPLY_WIDTH=$(( cut_width + suffix_width ))
      return 0
    fi
  done
  REPLY="$out"
  REPLY_WIDTH=$width
}

# Prints one line cut to the pane width; only its leading part ($2) gets the
# style $1, the rest ($3) prints plain.
print_line() {
  local style="$1" head="$2" rest="${3:-}" head_text
  fit_text "$head" "$line_width"
  head_text="$REPLY"
  fit_text "$head$rest" "$line_width"
  if [[ -n "$style" && -n "$rest" && "$REPLY" == "$head_text"?* ]]; then
    printf '%s%s%s%s\n' "$style" "$head_text" "$reset" "${REPLY#"$head_text"}"
  else
    printf '%s%s%s\n' "$style" "$REPLY" "${style:+$reset}"
  fi
}

rule() {
  local line
  printf -v line '%*s' "$line_width" ''
  printf '%s%s%s\n' "$dim" "${line// /$g_rule}" "$reset"
}

file_size() {
  wc -c <"$1" 2>/dev/null | tr -d ' ' || echo 0
}

# Prints one activity line, coloured by its marker and cut to the pane width.
# If an output/result preview is present after a tab, it prints indented and dimmed.
print_activity() {
  local line="$1" color="" tab=$'\t' main detail
  if [[ "$line" == *"$tab"* ]]; then
    main="${line%%${tab}*}"
    detail="${line#*${tab}}"
  else
    main="$line"
    detail=""
  fi
  case "$main" in
    "✓ "*) color="$green" ;;
    "✗ "*) color="$red" ;;
    "! "*) color="$yellow" ;;
    "⚙ "*|"→ "*|"✎ "*) color="$cyan" ;;
  esac
  print_line "$color" "$main"
  if [[ -n "$detail" ]]; then
    print_line "$dim" "$detail"
  fi
}

count_label() {
  local count="${1:-0}" singular="$2" plural="$3"
  if [[ "$count" == 1 ]]; then
    printf '%s %s' "$count" "$singular"
  else
    printf '%s %s' "$count" "$plural"
  fi
}

# "calls · failed · files · turns · tokens" for the status and summary lines.
metrics_label() {
  local engine="$1" state="$2" calls="$3" failures="$4" files="$5" turns="$6"
  local tokens_in="$7" tokens_cached="$8" tokens_out="$9" label call_word="call" call_words="calls"
  [[ "$engine" == ccr ]] && call_word="tool call" && call_words="tool calls"
  label="$(count_label "${calls:-0}" "$call_word" "$call_words") $g_dot ${failures:-0} failed $g_dot $(count_label "${files:-0}" "file changed" "files changed")"
  [[ -n "$turns" ]] && label+=" $g_dot $(count_label "$turns" turn turns)"
  if [[ -n "$tokens_in$tokens_out" && "${tokens_in:-0}${tokens_out:-0}" != 00 ]]; then
    label+=" $g_dot tokens in $(format_count "${tokens_in:-0}")"
    [[ -n "$tokens_cached" && "$tokens_cached" != 0 ]] && label+=" (cached $(format_count "$tokens_cached"))"
    label+=" $g_dot out $(format_count "${tokens_out:-0}")"
  elif [[ "$state" != running && "$engine" == ccr ]]; then
    label+=" $g_dot tokens n/a (router)"
  fi
  printf '%s' "$label"
}

# Sets state_style, state_head (the styled part) and state_tail for a state.
state_parts() {
  local state="$1" reason="$2" exit_status="$3"
  state_tail=""
  case "$state" in
    running) state_style="$yellow" state_head="$g_run RUNNING" ;;
    completed) state_style="$green" state_head="$g_ok COMPLETED" ;;
    partial) state_style="$yellow" state_head="$g_ok PARTIAL" state_tail="${reason:+: $reason}" ;;
    failed) state_style="$red" state_head="$g_fail FAILED" state_tail="${reason:+: $reason} (exit ${exit_status:-?})" ;;
    stopped) state_style="$yellow" state_head="$g_stop STOPPED" state_tail="${reason:+: $reason}" ;;
    lost) state_style="$red" state_head="? LOST" state_tail=": the worker process ended without a report" ;;
    *) state_style="" state_head="${state:-?}" ;;
  esac
}

# Follows one run without redrawing the screen: the header prints once,
# activity is appended as it happens, and only the last line (the status) is
# rewritten in place. A finished run gets a summary, the merge hint, and the
# start of the report.
monitor_christmas_enabled() {
  local mode="${SQUAD_THEME:-auto}"
  case "$mode" in
    christmas|CHRISTMAS|xmas|XMAS|on|ON|1) return 0 ;;
    off|OFF|none|NONE|0) return 1 ;;
    auto|AUTO|"")
      (( once == 0 && interactive == 1 && dumb == 0 )) || return 1
      local m="${SQUAD_THEME_MONTH:-$(date +%m)}"
      [[ "$m" == 12 || "$m" == 12* ]]
      ;;
    *) return 1 ;;
  esac
}

monitor_christmas_line() {
  local step="${1:-0}"
  if [[ "${SQUAD_ASCII:-0}" == 1 || "$g_dot" == "|" ]]; then
    fit_text "* + . =^> Merry Christmas <^= . + *" "$line_width"
  else
    local icon="❄"
    (( step % 2 == 1 )) && icon="✦"
    if (( line_width >= 54 )); then
      REPLY="🎄${icon} · 🦌🦌🛷🎅 · Merry Christmas · ${icon}🎄"
    elif (( line_width >= 26 )); then
      REPLY="🎄${icon} · 🦌🛷🎅 · ${icon}🎄"
    else
      fit_text "* Merry Christmas *" "$line_width"
    fi
  fi
}

watch_run() {
  local file="$1"
  local worker engine profile model role title task log report worktree engine_label
  worker="$(status_get "$file" worker)"
  engine="$(status_get "$file" engine)"
  profile="$(status_get "$file" profile)"
  model="$(status_get "$file" model)"
  role="$(status_get "$file" role)"
  title="$(status_get "$file" title)"
  task="$(status_get "$file" task)"
  log="$(status_get "$file" log)"
  report="$(status_get "$file" report)"
  worktree="$(status_get "$file" worktree)"
  engine_label="$engine"
  [[ "$engine" == codex && -n "$profile" ]] && engine_label="codex ($profile)"
  [[ "$engine" != codex && -n "$model" ]] && engine_label="$engine ($model)"

  update_width
  if monitor_christmas_enabled; then
    monitor_christmas_line 0
    printf '%s%s%s\n' "$green" "$REPLY" "$reset"
  fi
  print_line "$bold" "$worker" " $g_dot $engine_label $g_dot role ${role:-dev}"
  print_line "$dim" "Task:" " $title"
  print_line "" "$(squad_worker_model_label "$file")"
  [[ -n "$worktree" ]] && print_line "$dim" "Branch:" " squad/$worker (isolated worktree)"
  rule
  state_parts "$(effective_state "$file")" "$(status_get "$file" reason)" "$(status_get "$file" exit)"
  print_line "$state_style" "$state_head" "$state_tail in $(format_duration "$(elapsed_seconds "$file")")"
  if (( once == 0 )) && [[ -n "${SQUAD_WORKER_MONITOR_READY:-}" ]]; then
    printf '%s\n' "$$" >"$SQUAD_WORKER_MONITOR_READY"
  fi

  local printed=0 last_size=-1 size summary="" running_command="" state
  local calls="" failures="" files="" tokens_in="" tokens_cached="" tokens_out="" turns=""
  local status_shown=0 line index model_label last_model_label
  last_model_label="$(squad_worker_model_label "$file")"
  while true; do
    update_width
    model_label="$(squad_worker_model_label "$file")"
    if [[ "$model_label" != "$last_model_label" ]]; then
      (( status_shown == 1 )) && printf '%s' "$clear_line" && status_shown=0
      print_line "" "$model_label"
      last_model_label="$model_label"
    fi
    state="$(effective_state "$file")"
    size="$(file_size "$log")"
    if [[ "$size" != "$last_size" || "$state" != running ]]; then
      last_size="$size"
      summary="$(summarise_log "$log" "$engine")"
      IFS=$'\t' read -r calls failures files tokens_in tokens_cached tokens_out turns <<<"${summary%%$'\n'*}" || true
      running_command=""
      index=0
      while IFS= read -r line; do
        index=$(( index + 1 ))
        (( index == 1 )) && continue
        if [[ "$line" == "… running: "* ]]; then
          running_command="${line#… running: }"
          continue
        fi
        if (( index - 1 > printed )); then
          (( status_shown == 1 )) && printf '%s' "$clear_line" && status_shown=0
          print_activity "$line"
          printed=$(( index - 1 ))
        fi
      done <<<"$summary"
    fi
    if [[ "$state" != running ]] || (( once == 1 )); then
      break
    fi
    # The status line is rewritten in place, so only where the cursor may move.
    if [[ -n "$clear_line" ]]; then
      local status_text
      status_text="$g_run RUNNING $(format_duration "$(elapsed_seconds "$file")") $g_dot $(metrics_label "$engine" running \
        "$calls" "$failures" "$files" "$turns" "$tokens_in" "$tokens_cached" "$tokens_out")"
      [[ -n "$running_command" ]] && status_text+=" $g_dot $g_ellipsis $running_command"
      fit_text "$status_text" "$line_width"
      printf '%s%s%s%s' "$clear_line" "$yellow" "$REPLY" "$reset"
      status_shown=1
    fi
    sleep 1
  done
  (( status_shown == 1 )) && printf '%s' "$clear_line"

  rule
  state_parts "$state" "$(status_get "$file" reason)" "$(status_get "$file" exit)"
  print_line "$state_style" "$state_head" "$state_tail in $(format_duration "$(elapsed_seconds "$file")") $g_dot $(metrics_label \
    "$engine" "$state" "$calls" "$failures" "$files" "$turns" "$tokens_in" "$tokens_cached" "$tokens_out")"
  if [[ "$state" == running ]]; then
    return 0
  fi
  if [[ "$state" == completed && -n "$worktree" && -d "$worktree" ]]; then
    print_line "$dim" "Merge:" " squad-worker --merge $worker (or --discard $worker)"
  fi
  if [[ -s "$report" ]]; then
    rule
    while IFS= read -r line || [[ -n "$line" ]]; do
      print_line "" "$line"
    done < <(head -n "${SQUAD_MONITOR_REPORT_LINES:-15}" "$report")
  elif [[ "$state" != completed ]]; then
    print_line "$dim" "Log:" " $log"
  fi
  [[ -n "$task" ]] && print_line "$dim" "task $task"
  return 0
}

# One native directory scan imports changed legacy files; one query reads all runs.
# A failed supported query is visible, then the legacy view remains available.
indexed_runs() {
  local directory="$1" workspace
  squad_has_jq && squad_supports run || return 1
  [[ -d "$directory" ]] || return 1
  directory="$(cd "$directory" && pwd -P)" || return 1
  workspace="$(dirname "$(dirname "$directory")")"
  [[ -d "$workspace/.squad" ]] || return 1
  squad run list --json --workspace "$workspace" --directory "$directory" "${@:2}"
}

# Column widths of the --all table for the current pane width (0 = hidden).
# The least useful columns go first (role, calls, tokens, engine, elapsed);
# below that the task goes and the worker column narrows.
table_layout() {
  local drop used
  col_worker=12 col_engine=14 col_role=10 col_state=13 col_elapsed=8 col_calls=8 col_tokens=12 col_task=0
  for drop in none role calls tokens engine elapsed; do
    case "$drop" in
      role) col_role=0 col_state=9 ;;
      calls) col_calls=0 ;;
      tokens) col_tokens=0 ;;
      engine) col_engine=0 ;;
      elapsed) col_elapsed=0 ;;
    esac
    used=$(( col_worker + col_state ))
    (( col_engine == 0 )) || used=$(( used + col_engine + 1 ))
    (( col_role == 0 )) || used=$(( used + col_role + 1 ))
    (( col_elapsed == 0 )) || used=$(( used + col_elapsed + 1 ))
    (( col_calls == 0 )) || used=$(( used + col_calls + 1 ))
    (( col_tokens == 0 )) || used=$(( used + col_tokens + 1 ))
    # Two spaces before the task, which needs at least ten columns.
    if (( line_width - used - 2 >= 10 )); then
      col_task=$(( line_width - used - 2 ))
      return 0
    fi
  done
  col_worker=$(( line_width - col_state - 1 ))
  (( col_worker >= 3 )) || col_worker=3
}

# Appends one cell to table_text: $1 cut and padded to $2 columns, left
# aligned unless $3 is "right". A zero width hides the cell.
table_cell() {
  local width="$2" padding
  (( width > 0 )) || return 0
  fit_text "$1" "$width"
  printf -v padding '%*s' $(( width - REPLY_WIDTH )) ''
  [[ -z "$table_text" ]] || table_text+=' '
  if [[ "${3:-}" == right ]]; then table_text+="$padding$REPLY"; else table_text+="$REPLY$padding"; fi
}

# Sets REPLY to one table row: worker engine role state elapsed calls tokens task.
table_row() {
  table_text=""
  table_cell "$1" "$col_worker"
  table_cell "$2" "$col_engine"
  table_cell "$3" "$col_role"
  table_cell "$4" "$col_state"
  table_cell "$5" "$col_elapsed" right
  table_cell "$6" "$col_calls" right
  table_cell "$7" "$col_tokens" right
  if (( col_task > 0 )); then
    fit_text "$8" "$col_task"
    table_text+="  $REPLY"
  fi
  fit_text "$table_text" "$line_width"
}

# Appends each non-empty line of $1 to frame, cut to the pane width.
frame_lines() {
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    fit_text "$line" "$line_width"
    frame+="$REPLY"$'\n'
  done <<<"$1"
}

render_indexed() {
  local rows="$1" worker engine role state started finished pid tokens title profile requested model_source actual tier calls configured configured_source log summary label
  local elapsed now
  now="$(date +%s)"
  while IFS='|' read -r worker engine role state started finished pid tokens title profile requested model_source actual tier calls configured configured_source log; do
    [[ -n "$worker" ]] || continue
    if [[ "$state" == running && -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then state=lost; fi
    elapsed=$(( ${finished:-$now} - ${started:-$now} ))
    summary="$(summarise_log "$log" "$engine")"
    [[ "$engine" == codex && -n "$profile" ]] && engine="codex/$profile"
    [[ "$tokens" == null ]] && tokens='-' || tokens="$(format_count "$tokens")"
    table_row "$worker" "$engine" "$role" "$state" "$(format_duration "$elapsed")" "${calls:-0}" "$tokens" "$title"
    frame+="$REPLY"$'\n'
    label="requested=${requested:-default} source=${model_source:-unknown} actual=${actual:-unknown}"
    [[ "$engine" != agy ]] || label+=" configured=${configured:-unknown} configured_source=${configured_source:-unknown}"
    [[ -z "$tier" ]] || label+=" tier=$tier"
    [[ -z "$profile" ]] || label+=" profile=$profile"
    frame_lines "$label"
    frame_lines "$(printf '%s\n' "$summary" | tail -n +2 | tail -n 3)"
    found=1
  done < <(printf '%s' "$rows" | squad_jq -r '.[] | [ .worker_id, .engine, .details.role, .state,
    .details.started, .details.finished, .details.pid,
    (if (.metrics.tokens_in // .tokens_in) == null and (.metrics.tokens_out // .tokens_out) == null then "null" else ((.metrics.tokens_in // .tokens_in // 0) + (.metrics.tokens_out // .tokens_out // 0) | tostring) end),
    .details.title, .details.profile, (.details.requested_model // .details.model), .details.model_source, .details.actual_model, .details.model_tier, (.metrics.calls // 0), .details.configured_model, .details.configured_model_source, .details.log ]
    | map((. // "") | tostring | gsub("[|\\r\\n]"; " ")) | join("|")')
}

# Redraws the table in place (cursor home, clear each line) inside a
# synchronized update, so the dashboard never flashes.
render_all() {
  local directory="$1" frame="" file found=0 rows
  update_width
  if monitor_christmas_enabled; then
    monitor_christmas_line "$(date +%s)"
    frame+="$green$REPLY$reset"$'\n'
  fi
  table_layout
  table_row WORKER ENGINE ROLE STATE ELAPSED CALLS TOKENS TASK
  frame+="$bold$REPLY$reset"$'\n'
  if rows="$(indexed_runs "$directory" --metrics)"; then
    render_indexed "$rows"
  else
    while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    found=1
    local engine profile state metrics calls tokens_in tokens_out tokens="-"
    engine="$(status_get "$file" engine)"
    profile="$(status_get "$file" profile)"
    state="$(effective_state "$file")"
    metrics="$(summarise_log "$(status_get "$file" log)" "$engine")"
    local activity
    activity="$(printf '%s\n' "$metrics" | tail -n +2 | tail -n 3)"
    metrics="${metrics%%$'\n'*}"
    IFS=$'\t' read -r calls _ _ tokens_in _ tokens_out _ <<<"$metrics" || true
    [[ "$engine" == codex && -n "$profile" ]] && engine="codex/$profile"
    [[ -n "$tokens_in$tokens_out" ]] && tokens="$(format_count $(( ${tokens_in:-0} + ${tokens_out:-0} )))"
    table_row "$(status_get "$file" worker)" "$engine" "$(status_get "$file" role)" "$state" \
      "$(format_duration "$(elapsed_seconds "$file")")" "${calls:-0}" "$tokens" "$(status_get "$file" title)"
    frame+="$REPLY"$'\n'
    frame_lines "$(squad_worker_model_label "$file")"
    frame_lines "$activity"
    done < <(ls -t "$directory"/*.status 2>/dev/null)
  fi
  if (( found == 0 )); then
    fit_text "No worker runs in $directory yet." "$line_width"
    frame+="$REPLY"$'\n'
  fi
  if (( once == 1 )); then
    printf '%s' "$frame"
  elif (( interactive == 0 || dumb == 1 )); then
    # No cursor addressing: each frame follows the last after a blank line.
    printf '%s\n' "$frame"
  else
    printf '\033[?2026h\033[H%s\033[J\033[?2026l' "${frame//$'\n'/$'\033[K\n'}"
  fi
}

# One status-line label: running workers and tokens offloaded from Claude.
# Fresh tokens are input not served from cache plus output; cache reads are
# shown separately because they cost far less.
print_savings() {
  local directory="$1/.squad/workers"
  local since="${SQUAD_DEVKIT_SESSION_START:-0}"
  local running=0 offloaded=0 offloaded_cache=0 claude_tokens=0 claude_cache=0 runs=0
  local file engine started fresh cache tokens_in tokens_cached tokens_out
  local rows indexed_state indexed_pid indexed_engine indexed_fresh indexed_cache
  if rows="$(indexed_runs "$directory")"; then
    while IFS='|' read -r indexed_state indexed_pid indexed_engine indexed_fresh indexed_cache; do
      [[ -n "$indexed_state" ]] || continue
      runs=$(( runs + 1 ))
      if [[ "$indexed_state" == running ]]; then
        if [[ -z "$indexed_pid" ]] || kill -0 "$indexed_pid" 2>/dev/null; then running=$(( running + 1 )); fi
      fi
      if [[ "$indexed_engine" == claude ]]; then
        claude_tokens=$(( claude_tokens + indexed_fresh ))
        claude_cache=$(( claude_cache + indexed_cache ))
      else
        offloaded=$(( offloaded + indexed_fresh ))
        offloaded_cache=$(( offloaded_cache + indexed_cache ))
      fi
    done < <(printf '%s' "$rows" | squad_jq -r --argjson since "$since" '.[] | select((.details.started // "0" | if . == "" then "0" else . end | tonumber) >= $since)
      | [.state, .details.pid, .engine, ((.tokens_in // 0) - (.tokens_cached // 0) + (.tokens_out // 0)), (.tokens_cached // 0)]
      | map((. // "") | tostring | gsub("[|\\r\\n]"; " ")) | join("|")')
  else
    for file in "$directory"/*.status; do
    [[ -f "$file" ]] || continue
    started="$(status_get "$file" started)"
    (( ${started:-0} >= since )) || continue
    runs=$(( runs + 1 ))
    [[ "$(effective_state "$file")" == running ]] && running=$(( running + 1 ))
    engine="$(status_get "$file" engine)"
    tokens_in="$(status_get "$file" tokens_in)"
    tokens_cached="$(status_get "$file" tokens_cached)"
    tokens_out="$(status_get "$file" tokens_out)"
    fresh=$(( ${tokens_in:-0} - ${tokens_cached:-0} + ${tokens_out:-0} ))
    cache=$(( ${tokens_cached:-0} ))
    if [[ "$engine" == claude ]]; then
      claude_tokens=$(( claude_tokens + fresh ))
      claude_cache=$(( claude_cache + cache ))
    else
      offloaded=$(( offloaded + fresh ))
      offloaded_cache=$(( offloaded_cache + cache ))
    fi
    done
  fi
  local label="squad"
  if (( runs == 0 )); then
    label+=" idle"
  else
    (( running > 0 )) && label+=" ${running} running $g_dot"
    label+=" saved $(human_count "$offloaded") tok"
    (( offloaded_cache > 0 )) && label+=" (+$(human_count "$offloaded_cache") cache)"
    if (( claude_tokens > 0 || claude_cache > 0 )); then
      label+=" $g_dot claude workers $(human_count "$claude_tokens")"
      (( claude_cache > 0 )) && label+=" (+$(human_count "$claude_cache") cache)"
    fi
  fi
  if (( text == 1 )); then
    # A person reading a terminal gets one line that fits; programs get it all.
    if [[ -t 1 ]]; then fit_text "$label" "$line_width"; label="$REPLY"; fi
    printf '%s\n' "$label"
  else
    printf '{"label":"%s"}\n' "$label"
  fi
}

if (( savings == 1 )); then
  print_savings "${all_directory:-.}"
  exit 0
fi

if (( all == 1 )); then
  directory="${all_directory:-.squad/workers}"
  if (( interactive == 1 && dumb == 0 )); then
    printf '\033[?25l\033[2J'
    trap 'printf "\033[?25h"' EXIT
    trap 'exit 0' INT TERM
  fi
  while true; do
    render_all "$directory"
    (( once == 1 )) && exit 0
    sleep 2
  done
fi

if [[ -z "$status_file" ]]; then
  usage >&2
  exit 2
fi
if (( once == 0 )) && [[ "${SQUAD_ORCA_CLOSE_ON_EXIT:-0}" == 1 ]]; then
  trap 'close_orca_pane_on_exit' EXIT
  trap 'close_orca_pane_on_exit; trap - INT; kill -INT "$$"' INT
  trap 'close_orca_pane_on_exit; trap - TERM; kill -TERM "$$"' TERM
fi
for _ in $(seq 1 20); do
  [[ -f "$status_file" ]] && break
  sleep 0.25
done
# Start from a clean pane (some terminals echo the command that opened it);
# this is the only full clear, so nothing flickers afterwards.
if (( interactive == 1 && dumb == 0 )); then
  printf '\033[H\033[2J'
fi
watch_run "$status_file"
(( once == 1 )) && exit 0
update_width
# A finished pane closes on its own so dead panes do not pile up; -1 keeps the
# wait-for-Enter behaviour and 0 leaves at once.
hold="${SQUAD_WORKER_PANE_LINGER:-${SQUAD_WORKER_PANE_HOLD:-15}}"
case "$hold" in
  -1) ;;
  *)
    if [[ "$hold" =~ ^[0-9]{1,6}$ ]]; then hold=$(( 10#$hold )); else hold=15; fi
    ;;
esac
if (( hold < 0 )); then
  fit_text "Press Enter to close this pane." "$line_width"
  printf '\n%s%s%s' "$dim" "$REPLY" "$reset"
  read -r _ || true
elif (( hold > 0 )); then
  if [[ -n "$clear_line" ]]; then
    # One line redrawn in place, cut to the pane width so it never wraps into a
    # new line per second; any key closes the pane at once.
    for (( remaining = hold; remaining > 0; remaining-- )); do
      fit_text "Closing in ${remaining}s $g_dot press any key to close" "$line_width"
      printf '%s%s%s%s' "$clear_line" "$dim" "$REPLY" "$reset"
      read -r -n 1 -t 1 _ 2>/dev/null && break
    done
    printf '%s' "$clear_line"
  else
    # No countdown without cursor movement: one line, then wait.
    fit_text "Closing in ${hold}s $g_dot press any key to close" "$line_width"
    printf '%s\n' "$REPLY"
    read -r -n 1 -t "$hold" _ 2>/dev/null || true
  fi
fi
