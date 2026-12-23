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

tg_hook_main() {
  local event="${1:-}" label="${2:-}" input transcript text i
  # shellcheck source=squad-telegram-spool.sh
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/squad-telegram-spool.sh" || return 0
  tg_enabled || return 0
  [[ -n "$label" ]] || return 0
  input="$(cat)"
  case "$event" in
    stop)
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
      text="$(printf '%s' "$input" | squad_jq -r '.message // empty')"
      [[ -n "$text" ]] && tg_spool_put "$label" waiting "$text"
      ;;
  esac
  return 0
}

tg_hook_main "$@" >/dev/null 2>&1 || true
exit 0
