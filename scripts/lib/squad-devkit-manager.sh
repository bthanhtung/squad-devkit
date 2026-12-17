#!/usr/bin/env bash
# Runs one manager session in the current project: archives managers whose
# process has exited, joins the squad, starts the manager CLI with the role
# prompt, and leaves the squad when the CLI exits.
# Usage: squad-devkit-manager.sh <client> <instructions> [message]
# The instructions may contain {{MANAGER_ID}}, replaced by the joined agent ID;
# the message is the human's first request, shown in the chat.
set -euo pipefail

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$lib_dir/squad-tmux-launcher-helpers.sh"
source "$lib_dir/squad-devkit-agents.sh"
source "$lib_dir/squad-jq.sh"
source "$lib_dir/squad-platform.sh"
source "$lib_dir/squad-telegram-spool.sh"

client="$1"
validate_yolo_client "$client"
prompt_template="$2"
first_message="${3:-}"
pid_directory=".squad/managers"
mkdir -p "$pid_directory"

# A manager is stale when its recorded process is gone, or, for managers
# without a pid file, when it has not been seen for SQUAD_DEVKIT_STALE_MINUTES.
stale_cutoff=$(( $(date +%s) - ${SQUAD_DEVKIT_STALE_MINUTES:-30} * 60 ))
while IFS= read -r line; do
  [[ "$line" == *'"role":"manager-devkit"'* ]] || continue
  agent_id="$(printf '%s' "$line" | sed -n 's/^{"id":"\([^"]*\)".*/\1/p')"
  last_seen="$(printf '%s' "$line" | sed -n 's/.*"last_seen":\([0-9]*\).*/\1/p')"
  [[ -n "$agent_id" ]] || continue
  pid_file="$pid_directory/$agent_id.pid"
  if [[ -f "$pid_file" ]]; then
    squad_monitor_pid_alive "$(cat "$pid_file")" && continue
  elif [[ -n "$last_seen" ]] && (( last_seen >= stale_cutoff )); then
    continue
  fi
  squad leave "$agent_id" >/dev/null 2>&1 || true
  rm -f "$pid_file"
done < <(squad agents --json 2>/dev/null || true)

join_arguments=(join manager --role manager-devkit)
client_flag="$(squad_client_flag "$client")"
[[ -n "$client_flag" ]] && join_arguments+=(--client "$client_flag")
join_arguments+=(--protocol-version 2)
join_output="$(squad "${join_arguments[@]}")"
manager_id="$(printf '%s\n' "$join_output" | sed -n 's/.*Joined as \([^ ]*\) (role:.*/\1/p' | head -n 1)"
if [[ -z "$manager_id" ]]; then
  printf '%s\n' "$join_output" >&2
  echo "Could not join the squad as manager" >&2
  exit 1
fi
printf '%s\n' "$$" >"$pid_directory/$manager_id.pid"
# The Telegram remote finds this manager through the registry (a no-op unless
# telegram is set up).
telegram_label="$(basename "$PWD")/$manager_id"
tg_registry_write "$telegram_label" "$manager_id" "$PWD" "$$" "$client" || true
tg_ensure_daemon || true
leave_squad() {
  squad leave "$manager_id" >/dev/null 2>&1 || true
  tg_registry_remove "$$" || true
  rm -f "$pid_directory/$manager_id.pid"
}
trap leave_squad EXIT

# The launcher writes {{MANAGER_LABEL}} so the same instructions also fit a
# fallback manager.
build_instructions() {
  build_manager_instructions "$1" "$prompt_template" "$manager_id" "."
}

# squad-worker reads these, so workers report to this manager and record
# their tasks here even when they work in another project (--project).
export SQUAD_MANAGER_ID="$manager_id"
export SQUAD_DEVKIT_MANAGER_CLIENT="$client"
export SQUAD_DEVKIT_WORKSPACE="$PWD"
export SQUAD_DEVKIT_MANAGER_WRAPPER_PID="$$"
# Claude Code reports every background Bash exit (with the report) to the
# manager chat, so squad-worker must not also `squad send` the same completion
# or failure into the manager's inbox. Questions still reach the inbox.
if [[ "$client" == claude ]]; then
  export SQUAD_WORKER_NOTIFY=exit
fi
if winpid="$(squad_win_pid "$$")" && [[ -n "$winpid" ]]; then
  export SQUAD_DEVKIT_MANAGER_WRAPPER_WINPID="$winpid"
fi
SQUAD_WORKER_VIEW="${SQUAD_WORKER_VIEW:-$(devkit_config_get view)}"
export SQUAD_WORKER_VIEW="${SQUAD_WORKER_VIEW:-orchestration}"

# When Claude Code is the manager, a StopFailure hook hands the session to a
# fallback manager once the account hits its usage or billing limit.
fallback=""
handoff_marker="$pid_directory/$manager_id.handoff.json"
settings_file=""
if [[ "$client" == claude ]]; then
  fallback="${SQUAD_DEVKIT_FALLBACK_MANAGER-codex}"
  if [[ "$fallback" == none || "$fallback" == claude ]] || ! command -v "$fallback" >/dev/null 2>&1 ||
    ! is_manager_client "$fallback"; then
    fallback=""
  fi
fi
if [[ -n "$fallback" ]]; then
  validate_yolo_client "$fallback"
fi
rm -f "$handoff_marker"

# Session settings for Claude Code, passed with --settings and merged with the
# user's own: the fallback hook, and a status line that adds the squad label
# (running workers, tokens offloaded from Claude) to claude-hud's weekly quota
# view, or shows it alone when no status line is configured.
SQUAD_DEVKIT_SESSION_START="$(date +%s)"
export SQUAD_DEVKIT_SESSION_START
if [[ "$client" == claude ]] && squad_has_jq; then
  settings='{}'
  if [[ "${SQUAD_DEVKIT_YOLO:-0}" == 1 ]]; then
    settings='{"sandbox":{"enabled":false}}'
  fi
  if [[ -n "$fallback" ]]; then
    hook_command="$(shell_join "$lib_dir/squad-devkit-handoff-hook.sh" "$PWD/$handoff_marker")"
    settings="$(squad_jq -c --arg matcher "${SQUAD_DEVKIT_FALLBACK_ON:-rate_limit|billing_error}" --arg command "$hook_command" \
      '.hooks.StopFailure = [{matcher: $matcher, hooks: [{type: "command", command: $command}]}]' <<<"$settings")"
  fi
  if [[ "${SQUAD_DEVKIT_GUARD:-1}" != 0 ]]; then
    guard_command="$(shell_join "$lib_dir/squad-devkit-manager-guard.sh" "$PWD")"
    settings="$(squad_jq -c --arg command "$guard_command" \
      '.hooks.PreToolUse = [{matcher: "Edit|Write|MultiEdit|NotebookEdit|Bash", hooks: [{type: "command", command: $command}]}]' <<<"$settings")"
  fi
  if tg_enabled; then
    stop_command="$(shell_join "$lib_dir/squad-telegram-hook.sh" stop "$telegram_label")"
    notification_command="$(shell_join "$lib_dir/squad-telegram-hook.sh" notification "$telegram_label")"
    settings="$(squad_jq -c --arg stop "$stop_command" --arg notification "$notification_command" \
      '.hooks.Stop = [{hooks: [{type: "command", command: $stop, timeout: 10}]}]
       | .hooks.Notification = [{hooks: [{type: "command", command: $notification, timeout: 10}]}]' <<<"$settings")"
    guard_enabled=1
    tg_cfg_file="$(tg_config_file)"
    if [[ -f "$tg_cfg_file" ]] && grep -Eq "^(export[[:space:]]+)?TELEGRAM_GUARD=[\"']?0[\"']?$" "$tg_cfg_file" 2>/dev/null; then
      guard_enabled=0
    fi
    if [[ "$guard_enabled" == 1 ]]; then
      tg_guard_command="$(shell_join "$lib_dir/squad-telegram-guard.sh")"
      settings="$(squad_jq -c --arg guard "$tg_guard_command" \
        '.hooks.PreToolUse += [{matcher: "*", hooks: [{type: "command", command: $guard, timeout: 10}]}]' <<<"$settings")"
    fi
  fi
  if [[ "${SQUAD_DEVKIT_STATUSLINE:-1}" != 0 ]]; then
    savings_command="$(shell_join "$lib_dir/../squad-worker-monitor.sh" --savings "$PWD")"
    user_status_line="$(squad_jq -r '.statusLine.command // empty' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null || true)"
    if [[ "$user_status_line" == *claude-hud* ]]; then
      # claude-hud runs --extra-cmd only with this opt-in, set for this session.
      export CLAUDE_HUD_ALLOW_EXTRA_CMD=1
      settings="$(squad_jq -c --arg command "$user_status_line --extra-cmd $(shell_join "$savings_command")" \
        '.statusLine = {type: "command", command: $command}' <<<"$settings")"
    elif [[ -z "$user_status_line" ]]; then
      settings="$(squad_jq -c --arg command "$savings_command --text" \
        '.statusLine = {type: "command", command: $command}' <<<"$settings")"
    fi
  fi
  if [[ "$settings" != '{}' ]]; then
    settings_file="$pid_directory/$manager_id.settings.json"
    printf '%s\n' "$settings" >"$settings_file"
  fi
fi

if [[ -z "${SQUAD_DEVKIT_ROUTER_URL:-}" ]]; then
  # Tell the user once per project, not on every start.
  route_notice_marker="$pid_directory/.route-notice-shown"
  if [[ ! -e "$route_notice_marker" ]]; then
    echo 'squad-devkit: squad-route is not configured; record "squad-route: not configured" in each plan'"'"'s Triage.' >&2
    { mkdir -p "$pid_directory" && : >"$route_notice_marker"; } 2>/dev/null || true
  fi
fi

status=0
eval "$(manager_start_command "$client" "$(build_instructions "$client")" "$first_message" "$settings_file")" || status=$?
[[ -n "$settings_file" ]] && rm -f "$settings_file"
if [[ -z "$fallback" || ! -f "$handoff_marker" ]]; then
  exit "$status"
fi

# Hand off: write the recent conversation and task state for the fallback.
error="$(squad_jq -r '.error // "unknown"' "$handoff_marker" 2>/dev/null || echo unknown)"
transcript="$(squad_jq -r '.transcript_path // empty' "$handoff_marker" 2>/dev/null || true)"
handoff_notes="$pid_directory/$manager_id.handoff.md"
{
  printf '# Manager handoff\n\nClaude Code stopped with `%s` at %s.\n\n' "$error" "$(date '+%Y-%m-%d %H:%M')"
  printf '## Recent conversation\n\n'
  if [[ -f "$transcript" ]]; then
    squad_jq -r '
      select(.type == "user" or .type == "assistant") | . as $entry
      | (.message.content | if type == "string" then .
          else [.[]? | select(.type == "text") | .text] | join("\n") end) as $text
      | select(($text | length) > 0)
      | "**\($entry.type)**: \($text | .[0:1500])\n"' "$transcript" 2>/dev/null | tail -n 120
  else
    printf '(transcript not available)\n'
  fi
  printf '\n## Squad tasks\n\n```\n%s\n```\n' "$(squad task list 2>&1 | tail -n 80)"
  printf '\nPlans: .squad/plans/  Worker reports: .squad/workers/\n'
} >"$handoff_notes"
rm -f "$handoff_marker"

printf '\n\033[1m[squad-devkit] Claude Code stopped (%s). Handing over to %s as manager.\033[0m\n\n' \
  "$error" "$(manager_label "$fallback")" >&2
handoff_message="Claude Code, the previous manager of this squad, stopped because it hit a limit ($error). You are now the manager, with the same squad ID. Read $PWD/$handoff_notes (recent conversation and task state), .squad/plans/, and squad task list. Any workers already started under Claude Code still have SQUAD_WORKER_NOTIFY=exit and will not message your inbox when they finish, so inspect them directly with squad-worker --list and their .squad/workers/ status/report files instead of waiting on squad receive --wait for them; rerun unfinished tasks if needed. Then tell the human briefly where things stand and continue the work."
status=0
unset SQUAD_WORKER_NOTIFY
export SQUAD_DEVKIT_MANAGER_CLIENT="$fallback"
eval "$(manager_start_command "$fallback" "$(build_instructions "$fallback")" "$handoff_message")" || status=$?
exit "$status"
