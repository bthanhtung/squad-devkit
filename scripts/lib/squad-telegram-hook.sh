#!/usr/bin/env bash
# Claude Code hook for the Telegram remote: queues the manager's last reply
# (Stop) or a "waiting for you" message (Notification) in the outbox spool.
# Usage: squad-telegram-hook.sh <stop|notification> <label>   (hook JSON on stdin)
# Never blocks or alters the session: always exits 0 and prints nothing.

# Prints the text of the turn's final main-thread assistant entry (after the
# last real user prompt). Empty when that entry has no text or is absent.
tg_hook_transcript_text() {
  tail -n 40 "$1" | squad_jq -Rrs '
    [split("\n")[] | fromjson? | select(type == "object" and .isSidechain != true)] as $e
    | ([range(0; $e | length) as $i
        | select($e[$i].type == "user"
          and ($e[$i].message.content
            | type == "string" or (type == "array" and any(.[]?; type == "object" and .type == "text"))))
        | $i] | last // -1) as $u
    | [$e[($u + 1):][] | select(.type == "assistant")] | last
    | if . == null then empty
      else (.message.content | if type == "string" then .
          else [.[]? | select(type == "object" and .type == "text") | .text] | join("\n") end)
      end'
}

# True when the config file opts back into idle "waiting for your input" notices.
tg_hook_notify_idle() {
  local file value
  file="$(tg_config_file)"
  [[ -f "$file" ]] || return 1
  value="$(sed -nE 's/^(export[[:space:]]+)?TELEGRAM_NOTIFY_IDLE=//p' "$file" 2>/dev/null | tail -n 1 | tr -d "\"'")"
  case "$(_tg_lower "$value")" in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# tg_hook_prompt_from_telegram TRANSCRIPT: true when the turn's last real user
# prompt was typed into the pane by the Telegram bridge (it starts "[telegram]").
tg_hook_prompt_from_telegram() {
  local prompt
  prompt="$(tail -n 3000 "$1" | squad_jq -Rrs '
    [split("\n")[] | fromjson? | select(type == "object" and .isSidechain != true and .type == "user")
      | .message.content
      | if type == "string" then .
        elif type == "array" then ([.[]? | select(type == "object" and .type == "text") | .text] | join("\n"))
        else "" end
      | select(length > 0)] | last // ""' 2>/dev/null)"
  [[ "$prompt" == "[telegram]"* ]]
}

tg_hook_main() {
  local event="${1:-}" label="${2:-}" input transcript text type i
  # shellcheck source=squad-telegram-spool.sh
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/squad-telegram-spool.sh" || return 0
  tg_enabled || return 0
  [[ -n "$label" ]] || return 0
  input="$(cat)"
  case "$event" in
    stop)
      # TELEGRAM_NOTIFY_REPLY=telegram: push only turns started from Telegram.
      if [[ "$(tg_notify_reply_mode)" == telegram ]]; then
        transcript="$(printf '%s' "$input" | squad_jq -r '.transcript_path // empty')"
        [[ -n "$transcript" && -f "$transcript" ]] && tg_hook_prompt_from_telegram "$transcript" || return 0
      fi
      # Newer Claude Code versions send the final reply on Stop directly.
      text="$(printf '%s' "$input" | squad_jq -r '
        if (.last_assistant_message | type) == "string" then .last_assistant_message else empty end')"
      if [[ -z "$text" ]]; then
        transcript="$(printf '%s' "$input" | squad_jq -r '.transcript_path // empty')"
        [[ -n "$transcript" && -f "$transcript" ]] || return 0
        # Claude Code can still be writing the final entry when Stop runs;
        # retry briefly. If the turn has no text, send nothing rather than an
        # older reply.
        i=0
        while [[ -z "$text" && "$i" -lt 15 ]]; do
          text="$(tg_hook_transcript_text "$transcript")"
          if [[ -z "$text" && "$i" -lt 14 ]]; then
            sleep 0.2
          fi
          i=$((i + 1))
        done
      fi
      [[ -n "$text" ]] && tg_spool_put "$label" reply "$text"
      ;;
    notification)
      tg_notify_waiting || return 0
      type="$(printf '%s' "$input" | squad_jq -r '.notification_type // empty')"
      text="$(printf '%s' "$input" | squad_jq -r '.message // empty')"
      if [[ "$(_tg_lower "$type")" == idle_prompt ]] \
        || [[ "$(_tg_lower "$text")" == "claude is waiting for your input"* ]]; then
        tg_hook_notify_idle || return 0
      fi
      [[ -n "$text" ]] && tg_spool_put "$label" waiting "$text"
      ;;
  esac
  return 0
}

tg_hook_main "$@" >/dev/null 2>&1 || true
exit 0
