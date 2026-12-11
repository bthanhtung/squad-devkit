#!/usr/bin/env bash
# `squad-devkit tabs` and `squad-devkit relaunch`: the running manager
# sessions on this machine, which of them are stale, and how to restart one
# without losing its conversation. A tab is stale when a file it read at
# startup changed afterwards (its role prompt, the installed template, the
# config, telegram.env, or the project's CLAUDE.md): the tab keeps the old
# version until it is relaunched. Listing never signals a process; relaunch
# types /exit and never kills.

tabs_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tabs_template="$tabs_lib_dir/../../templates/devkit/manager-devkit.md"

tabs_usage() {
  cat <<'EOF'
Usage: squad-devkit tabs [--json]

List running manager sessions: manager ID, PID, start time, project, pane,
client, Claude Code session, and whether the tab is stale. STALE=yes names the
files that changed after the tab started (role prompt, installed template,
telegram.env, config, CLAUDE.md). `squad-devkit relaunch` restarts a stale tab
with its own conversation.
  --json  Print the sessions as one JSON array
EOF
}

tabs_ps_command() { ps -p "$1" -o command= 2>/dev/null || true; }

tabs_ps_lstart() {
  ps -p "$1" -o lstart= 2>/dev/null | sed 's/[[:space:]]*$//' || true
}

# The session's project directory; the manager registry covers a failed lsof.
tabs_process_cwd() {
  lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1
}

tabs_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || printf '0'; }

# Epoch seconds of a `ps -o lstart=` value (BSD then GNU date spellings).
tabs_start_epoch() {
  local lstart="$1" epoch=""
  [[ -n "$lstart" ]] || return 0
  epoch="$(LC_ALL=C date -j -f "%a %b %d %T %Y" "$lstart" +%s 2>/dev/null || true)"
  [[ -n "$epoch" ]] || epoch="$(LC_ALL=C date -d "$lstart" +%s 2>/dev/null || true)"
  [[ "$epoch" =~ ^[0-9]+$ ]] && printf '%s' "$epoch"
}

# The client a manager wrapper was started with: the argument after its name.
tabs_client() {
  if [[ "$1" =~ squad-devkit-manager\.sh[[:space:]]+([A-Za-z0-9_-]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

# Candidate manager wrapper pids: pgrep, plus every pid file the launcher
# wrote in the current or the manager's workspace.
tabs_candidate_pids() {
  local dir file pid
  local dirs=()
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -f 'squad-devkit-manager' 2>/dev/null || true
  fi
  dirs=("$PWD")
  [[ -z "${SQUAD_DEVKIT_WORKSPACE:-}" ]] || dirs+=("$SQUAD_DEVKIT_WORKSPACE")
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    for file in "$dir/.squad/managers"/*.pid; do
      [[ -f "$file" ]] || continue
      pid="$(cat "$file" 2>/dev/null || true)"
      [[ "$pid" =~ ^[0-9]+$ ]] && printf '%s\n' "$pid"
    done
  done
}

# The manager ID whose pid file in $2 (or the current workspace) holds $1.
tabs_manager_id() {
  local pid="$1" project="$2" dir file id=""
  local dirs=()
  [[ "$project" != "-" ]] && dirs+=("$project/.squad/managers")
  [[ -z "${SQUAD_DEVKIT_WORKSPACE:-}" ]] || dirs+=("$SQUAD_DEVKIT_WORKSPACE/.squad/managers")
  dirs+=("$PWD/.squad/managers")
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    [[ -d "$dir" ]] || continue
    for file in "$dir"/*.pid; do
      [[ -f "$file" ]] || continue
      [[ "$(cat "$file" 2>/dev/null || true)" == "$pid" ]] || continue
      id="$(basename "$file" .pid)"
      break 2
    done
  done
  printf '%s' "$id"
}

# pid<TAB>pane for every herdr pane whose foreground process group is the pane
# agent. herdr is the only terminal this machine can map and type into; the
# mapping is built once per invocation.
tabs_herdr_panes() {
  if [[ -n "${tabs_herdr_panes_cache+x}" ]]; then
    printf '%s' "$tabs_herdr_panes_cache"
    return 0
  fi
  tabs_herdr_panes_cache=""
  command -v herdr >/dev/null 2>&1 || return 0
  local listing pane info pid
  listing="$(herdr pane list 2>/dev/null || true)"
  [[ -n "$listing" ]] || return 0
  while IFS= read -r pane; do
    [[ -n "$pane" ]] || continue
    info="$(herdr pane process-info --pane "$pane" 2>/dev/null || true)"
    pid="$(printf '%s' "$info" |
      grep -o '"foreground_process_group_id":[0-9]*' |
      grep -o '[0-9]*$' | head -n 1)"
    [[ -n "$pid" ]] || continue
    tabs_herdr_panes_cache+="$pid"$'\t'"$pane"$'\n'
  done < <(printf '%s' "$listing" | grep -o '"pane_id":"[^"]*"' |
    sed 's/^"pane_id":"//; s/"$//')
  printf '%s' "$tabs_herdr_panes_cache"
}

# The herdr pane running manager pid $1 (empty when herdr does not map it).
tabs_herdr_pane() {
  if [[ -z "${tabs_herdr_panes_cache+x}" ]]; then
    tabs_herdr_panes >/dev/null
  fi
  printf '%s' "${tabs_herdr_panes_cache:-}" |
    awk -F '\t' -v pid="$1" '$1 == pid { print $2; exit }'
}

# The agent lifecycle status herdr reports for pane $1 (working, idle, ...).
# The whole agent list is one call because relaunch asks for every candidate.
tabs_herdr_status() {
  local pane="$1" listing=""
  if [[ -z "${tabs_herdr_status_cache+x}" ]]; then
    tabs_herdr_status_cache=""
    if command -v herdr >/dev/null 2>&1 && squad_has_jq; then
      listing="$(herdr agent list 2>/dev/null || true)"
      if [[ -n "$listing" ]]; then
        tabs_herdr_status_cache="$(printf '%s' "$listing" |
          squad_jq -r '.result.agents[]? |
            select((.pane_id | type) == "string" and (.agent_status | type) == "string") |
            "\(.pane_id)\t\(.agent_status)"' 2>/dev/null || true)"
      fi
    fi
  fi
  printf '%s\n' "${tabs_herdr_status_cache:-}" |
    awk -F '\t' -v pane="$pane" '$1 == pane { print $2; exit }'
}

# label<TAB>path for every file a manager tab read at startup.
tabs_watch_entries() {
  local project="$1" config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/squad-devkit"
  printf '%s\t%s\n' '.squad/roles/manager-devkit.md' "$project/.squad/roles/manager-devkit.md"
  printf '%s\t%s\n' 'templates/devkit/manager-devkit.md' "$tabs_template"
  printf '%s\t%s\n' 'telegram.env' "${SQUAD_DEVKIT_TELEGRAM_CONFIG:-$config_dir/telegram.env}"
  printf '%s\t%s\n' 'config' "${SQUAD_DEVKIT_CONFIG:-$config_dir/config}"
  printf '%s\t%s\n' 'CLAUDE.md' "$project/CLAUDE.md"
}

# label<TAB>path for each watched file modified after the session started.
tabs_changed_files() {
  local project="$1" start_epoch="$2" label path mtime
  [[ "$start_epoch" =~ ^[0-9]+$ ]] && (( start_epoch > 0 )) || return 0
  while IFS=$'\t' read -r label path; do
    [[ -f "$path" ]] || continue
    mtime="$(tabs_mtime "$path")"
    [[ "$mtime" =~ ^[0-9]+$ ]] || continue
    (( mtime > start_epoch )) && printf '%s\t%s\n' "$label" "$path"
  done < <(tabs_watch_entries "$project")
}

tabs_json_string() {
  local text="$1"
  text="${text//\\/\\\\}"
  text="${text//\"/\\\"}"
  text="${text//$'\n'/\\n}"
  text="${text//$'\t'/\\t}"
  printf '"%s"' "$text"
}

# The session ID in the Claude Code session file $1, empty when it is missing
# or malformed. The file holds one compact JSON object; the ID is validated
# before it can ever reach a shell command.
tabs_session_file_id() {
  local file="$1" id=""
  [[ -f "$file" ]] || return 0
  id="$(tr -d '\n\r' <"$file" 2>/dev/null |
    sed -n 's/.*"sessionId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  [[ "$id" =~ ^[0-9a-fA-F-]{8,64}$ ]] || return 0
  printf '%s' "$id"
}

# Child pids of $1. pgrep is cheapest; ps covers a machine where pgrep omits
# the caller's own process chain.
tabs_child_pids() {
  local pid="$1" found
  found="$(pgrep -P "$pid" 2>/dev/null || true)"
  if [[ -z "$found" ]]; then
    found="$(ps -axo pid=,ppid= 2>/dev/null | awk -v p="$pid" '$2 == p { print $1 }')"
  fi
  [[ -n "$found" ]] || return 0
  printf '%s\n' "$found"
}

# Pids up to two levels below manager pid $1 whose process name is claude.
# The wrapper is the parent of the Claude Code process and the session file is
# keyed by that child, not by the wrapper.
tabs_claude_children() {
  local pid="$1" level1 level2 parent child comm
  level1="$(tabs_child_pids "$pid")"
  level2=""
  for parent in $level1; do
    level2="$level2 $(tabs_child_pids "$parent")"
  done
  for child in $level1 $level2; do
    comm="$(ps -o comm= -p "$child" 2>/dev/null || true)"
    [[ "$comm" == *claude ]] || continue
    printf '%s\n' "$child"
  done
}

# The Claude Code session ID recorded for manager pid $1, empty when no session
# file exists (the process is gone) or it is malformed. The manager wrapper pid
# has no session file of its own: look through the claude child pids.
tabs_session_id() {
  local dir="${SQUAD_DEVKIT_CLAUDE_SESSIONS_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/sessions}"
  local pid="$1" id child
  id="$(tabs_session_file_id "$dir/$pid.json")"
  if [[ -z "$id" ]]; then
    while IFS= read -r child; do
      [[ -n "$child" ]] || continue
      id="$(tabs_session_file_id "$dir/$child.json")"
      [[ -n "$id" ]] && break
    done < <(tabs_claude_children "$pid")
  fi
  [[ -n "$id" ]] || return 0
  printf '%s' "$id"
}

# One TAB record per running manager session: manager, pid, client, started,
# start epoch, project, herdr pane, Claude Code session ID, and the stale
# labels.
tabs_sessions() {
  local pid command project client started start_epoch manager pane session labels label path
  # Build the pane map once in this shell, not once per pane lookup.
  tabs_herdr_panes >/dev/null
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    command="$(tabs_ps_command "$pid")"
    [[ "$command" == *squad-devkit-manager.sh* ]] || continue
    # An editor buffer named like the wrapper has no client argument.
    client="$(tabs_client "$command")"
    [[ -n "$client" ]] || continue
    project="$(tabs_process_cwd "$pid")"
    [[ -n "$project" ]] || project="-"
    started="$(tabs_ps_lstart "$pid")"
    start_epoch="$(tabs_start_epoch "$started")"
    manager="$(tabs_manager_id "$pid" "$project")"
    [[ -n "$manager" ]] || manager="-"
    pane="$(tabs_herdr_pane "$pid")"
    session="$(tabs_session_id "$pid")"
    labels=""
    if [[ "$project" != "-" ]]; then
      while IFS=$'\t' read -r label path; do
        [[ -n "$label" ]] || continue
        labels="${labels:+$labels, }$label"
      done < <(tabs_changed_files "$project" "$start_epoch")
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$manager" "$pid" "$client" "$started" "${start_epoch:--}" \
      "$project" "${pane:--}" "${session:--}" "$labels"
  done < <(tabs_candidate_pids | sort -un)
}

squad_devkit_tabs_main() {
  local json=0 arg
  for arg in "$@"; do
    case "$arg" in
      --json) json=1 ;;
      -h | --help) tabs_usage; return 0 ;;
      *) echo "Unknown option: $arg" >&2; tabs_usage >&2; return 2 ;;
    esac
  done

  local manager pid client started start_epoch project pane session labels
  local label path index stale_bool first epoch session_short
  local managers=() pids=() clients=() starteds=() epochs=() projects=() panes=()
  local sessions=() stale_labels=() count=0
  while IFS=$'\t' read -r manager pid client started start_epoch project pane session labels; do
    [[ -n "$pid" ]] || continue
    managers[$count]="$manager"
    pids[$count]="$pid"
    clients[$count]="$client"
    starteds[$count]="$started"
    epochs[$count]="$start_epoch"
    projects[$count]="$project"
    panes[$count]="$pane"
    sessions[$count]="$session"
    stale_labels[$count]="$labels"
    count=$((count + 1))
  done < <(tabs_sessions)

  if (( json == 1 )); then
    printf '['
    for (( index = 0; index < count; index++ )); do
      (( index == 0 )) || printf ','
      stale_bool=false
      [[ -z "${stale_labels[$index]}" ]] || stale_bool=true
      epoch="${epochs[$index]}"
      [[ "$epoch" =~ ^[0-9]+$ ]] || epoch=null
      printf '\n  {"manager":%s,"pid":%s,"client":%s,"started":%s,"started_epoch":%s,"project":%s,"pane":%s,"sessionId":%s,"stale":%s,"changed":[' \
        "$(tabs_json_string "${managers[$index]}")" \
        "${pids[$index]}" \
        "$(tabs_json_string "${clients[$index]}")" \
        "$(tabs_json_string "${starteds[$index]}")" \
        "$epoch" \
        "$(tabs_json_string "${projects[$index]}")" \
        "$(tabs_json_string "${panes[$index]}")" \
        "$(tabs_json_string "${sessions[$index]}")" \
        "$stale_bool"
      first=1
      if [[ -n "${stale_labels[$index]}" && "${epochs[$index]}" =~ ^[0-9]+$ &&
        "${projects[$index]}" != "-" ]]; then
        while IFS=$'\t' read -r label path; do
          [[ -n "$path" ]] || continue
          (( first == 1 )) || printf ','
          first=0
          printf '%s' "$(tabs_json_string "$path")"
        done < <(tabs_changed_files "${projects[$index]}" "${epochs[$index]}")
      fi
      printf ']}'
    done
    (( count == 0 )) || printf '\n'
    printf ']\n'
    return 0
  fi

  if (( count == 0 )); then
    printf 'No running manager sessions.\n'
    return 0
  fi
  local rows=()
  rows+=("$(printf 'MANAGER\tPID\tSTARTED\tPROJECT\tPANE\tCLIENT\tSESSION\tSTALE')")
  for (( index = 0; index < count; index++ )); do
    session_short="${sessions[$index]}"
    [[ "$session_short" == "-" ]] || session_short="${session_short:0:8}"
    if [[ -n "${stale_labels[$index]}" ]]; then
      rows+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\tyes: %s' \
        "${managers[$index]}" "${pids[$index]}" "${starteds[$index]}" \
        "${projects[$index]}" "${panes[$index]:--}" "${clients[$index]:--}" \
        "$session_short" "${stale_labels[$index]}")")
    else
      rows+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\tno' \
        "${managers[$index]}" "${pids[$index]}" "${starteds[$index]}" \
        "${projects[$index]}" "${panes[$index]:--}" "${clients[$index]:--}" \
        "$session_short")")
    fi
  done
  if command -v column >/dev/null 2>&1; then
    printf '%s\n' "${rows[@]}" | column -t -s "$(printf '\t')"
  else
    printf '%s\n' "${rows[@]}"
  fi
}

relaunch_usage() {
  cat <<'EOF'
Usage: squad-devkit relaunch [--stale|--all|<manager-id>...] [--dry-run] [--yes]

Restart idle manager tabs so they pick up the current role prompt and config,
keeping their conversation with `squad-devkit --resume <session-id>`: each tab
resumes its own Claude Code conversation, never the most recent one in the
shared project directory. Defaults to stale tabs. Only herdr panes are handled.
A tab whose Claude Code session ID cannot be read is skipped.
  --stale       Tabs whose watched files changed after they started (default)
  --all         Every idle manager tab with a herdr pane
  --dry-run     Print the plan without typing into any pane
  --yes         Do not ask for confirmation
The calling tab ($SQUAD_MANAGER_ID) is never relaunched, a tab whose agent is
working is skipped, and a manager that ignores /exit is reported, never killed.
EOF
}

squad_devkit_relaunch_main() {
  local dry_run=0 assume_yes=0 select_all=0 arg
  local wanted=()
  for arg in "$@"; do
    case "$arg" in
      --stale) ;;
      --all) select_all=1 ;;
      --dry-run) dry_run=1 ;;
      --yes | -y) assume_yes=1 ;;
      -h | --help) relaunch_usage; return 0 ;;
      --*) echo "Unknown option: $arg" >&2; relaunch_usage >&2; return 2 ;;
      *) wanted+=("$arg") ;;
    esac
  done

  local caller="${SQUAD_MANAGER_ID:-}"
  local manager pid client started epoch project pane session labels status answer index id
  local found unknown=0 count=0
  local managers=() pids=() panes=() sessions=() stale=()
  while IFS=$'\t' read -r manager pid client started epoch project pane session labels; do
    [[ -n "$pid" ]] || continue
    managers[$count]="$manager"
    pids[$count]="$pid"
    panes[$count]="$pane"
    sessions[$count]="$session"
    stale[$count]="$labels"
    count=$((count + 1))
  done < <(tabs_sessions)

  local candidates=()
  if (( ${#wanted[@]} > 0 )); then
    for id in "${wanted[@]}"; do
      found=0
      for (( index = 0; index < count; index++ )); do
        [[ "${managers[$index]}" == "$id" ]] || continue
        found=1
        candidates+=("$index")
      done
      if (( found == 0 )); then
        printf 'Skipping %s: no running manager session.\n' "$id"
        unknown=1
      fi
    done
  else
    for (( index = 0; index < count; index++ )); do
      if (( select_all == 0 )) && [[ -z "${stale[$index]}" ]]; then
        continue
      fi
      candidates+=("$index")
    done
  fi
  (( unknown == 0 )) || return 2

  local target_managers=() target_pids=() target_panes=() target_sessions=()
  local target_count=0
  for index in ${candidates[@]+"${candidates[@]}"}; do
    manager="${managers[$index]}"
    pid="${pids[$index]}"
    pane="${panes[$index]}"
    if [[ -z "$pane" || "$pane" == "-" ]]; then
      printf 'Skipping %s (pid %s): no herdr pane.\n' "$manager" "$pid"
      continue
    fi
    if [[ -n "$caller" && "$manager" == "$caller" ]]; then
      printf 'Skipping %s (pid %s): this tab.\n' "$manager" "$pid"
      continue
    fi
    status="$(tabs_herdr_status "$pane")"
    if [[ "$status" != idle ]]; then
      printf 'Skipping %s (pid %s, pane %s): agent is %s, not idle.\n' \
        "$manager" "$pid" "$pane" "${status:-unknown}"
      continue
    fi
    # Read the tab's own conversation before /exit: the session file is gone
    # once the process exits. Never fall back to the most recent conversation.
    session="${sessions[$index]}"
    if [[ -z "$session" || "$session" == "-" ]]; then
      printf 'Skipping %s (pid %s): no Claude session id for pid %s; not relaunched.\n' \
        "$manager" "$pid" "$pid"
      continue
    fi
    target_managers+=("$manager")
    target_pids+=("$pid")
    target_panes+=("$pane")
    target_sessions+=("$session")
    target_count=$((target_count + 1))
  done

  if (( target_count == 0 )); then
    printf 'No tabs to relaunch.\n'
    return 0
  fi
  printf 'Relaunch plan:\n'
  for (( index = 0; index < target_count; index++ )); do
    printf '  %s (pid %s, pane %s)\n' \
      "${target_managers[$index]}" "${target_pids[$index]}" "${target_panes[$index]}"
  done
  if (( dry_run == 1 )); then
    printf 'Dry run: nothing typed.\n'
    return 0
  fi
  if (( assume_yes == 0 )); then
    if [[ ! -t 0 ]]; then
      printf 'relaunch: --yes is required when stdin is not a terminal.\n' >&2
      return 2
    fi
    printf 'Relaunch %d tab(s)? [y/N] ' "$target_count"
    read -r answer || answer=""
    case "$answer" in
      y | Y | yes | YES) ;;
      *)
        printf 'Cancelled.\n'
        return 0
        ;;
    esac
  fi

  local waited wait_limit="${SQUAD_DEVKIT_RELAUNCH_WAIT:-30}"
  [[ "$wait_limit" =~ ^[0-9]+$ ]] || wait_limit=30
  for (( index = 0; index < target_count; index++ )); do
    manager="${target_managers[$index]}"
    pid="${target_pids[$index]}"
    pane="${target_panes[$index]}"
    if ! herdr pane send-text "$pane" '/exit' >/dev/null 2>&1; then
      printf 'Skipping %s (pid %s, pane %s): could not type /exit.\n' "$manager" "$pid" "$pane"
      continue
    fi
    if ! herdr pane send-keys "$pane" Enter >/dev/null 2>&1; then
      printf 'Skipping %s (pid %s, pane %s): could not press Enter.\n' "$manager" "$pid" "$pane"
      continue
    fi
    waited=0
    while kill -0 "$pid" 2>/dev/null && (( waited < wait_limit )); do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      printf 'Skipping %s (pid %s, pane %s): still running %ss after /exit; not killed.\n' \
        "$manager" "$pid" "$pane" "$waited"
      continue
    fi
    if ! herdr pane send-text "$pane" "squad-devkit --resume ${target_sessions[$index]}" >/dev/null 2>&1 ||
      ! herdr pane send-keys "$pane" Enter >/dev/null 2>&1; then
      printf 'Relaunch failed for %s (pid %s, pane %s): could not type the resume command.\n' \
        "$manager" "$pid" "$pane"
      continue
    fi
    printf 'Relaunched %s (pane %s) with squad-devkit --resume %s.\n' \
      "$manager" "$pane" "${target_sessions[$index]}"
  done
}
