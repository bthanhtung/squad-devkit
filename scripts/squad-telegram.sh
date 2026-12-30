#!/usr/bin/env bash
# Telegram remote daemon: one bot controls every running squad-devkit manager.
# Usage: squad-telegram.sh setup | start | stop | status | run
#
# Security model: only the paired private chat is served; everything else is
# dropped without a reply. Phone text is stripped of control characters and
# escape sequences, then typed into the manager's pane with herdr or tmux, always
# as separate argv elements (never through eval or sh -c). The bot token only
# travels on curl's stdin, and the log holds event kinds and labels, never
# message bodies, the token or the chat id.
set -euo pipefail

source_file="${BASH_SOURCE[0]}"
while [[ -L "$source_file" ]]; do
  source_directory="$(cd "$(dirname "$source_file")" && pwd)"
  link_target="$(readlink "$source_file")"
  if [[ "$link_target" == /* ]]; then source_file="$link_target"; else source_file="$source_directory/$link_target"; fi
done
script_dir="$(cd "$(dirname "$source_file")" && pwd)"
self="$script_dir/$(basename "$source_file")"
# shellcheck source=lib/squad-telegram-spool.sh
source "$script_dir/lib/squad-telegram-spool.sh"

state_dir="$(tg_state_dir)"
config_file="$(tg_config_file)"
pid_file="$state_dir/daemon.pid"
log_file="$state_dir/daemon.log"
token=""
chat_id=""
TG_RESP=""
TG_CODE=0   # HTTP status of the last call; 0 when curl itself failed
TG_SENT=0   # chunks the last send_msg delivered
lock_held=0

usage() {
  cat <<'EOF'
Usage: squad-telegram setup | start | stop | status | run

  setup   Ask for the bot token, pair this laptop with your Telegram chat
  start   Run the daemon in the background
  stop    Stop the background daemon
  status  Show whether it runs, whether it is paired, and the live managers
  run     Run the daemon in the foreground
EOF
}

ensure_state_dir() {
  (umask 077 && mkdir -p "$state_dir") || exit 1
  chmod 700 "$state_dir" 2>/dev/null || true
}

log() {
  [[ -d "$state_dir" ]] || return 0
  (umask 077 && printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$log_file") 2>/dev/null || true
}

cfg_get() {
  { sed -nE "s/^(export[[:space:]]+)?$1=//p" "$config_file" 2>/dev/null || true; } | tail -n 1 | tr -d "\"'"
}

# ---------------------------------------------------------------- Bot API

# tg_api METHOD [JSON_BODY]: sets TG_RESP to the response body; returns 0 only
# on HTTP 200 with "ok": true. The URL (token) and the body go to curl on stdin
# as a config, so neither shows in ps. Errors are not logged: curl's own message
# is dropped.
tg_api() {
  local method="$1" body="${2:-}" cfg out code
  cfg="$(printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$token" "$method")"
  if [[ -n "$body" ]]; then
    body="$(printf '%s' "$body" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
    cfg="$cfg"$'\nheader = "Content-Type: application/json"\ndata-binary = "'"$body"'"'
  fi
  TG_RESP=""
  TG_CODE=0
  out="$(printf '%s\n' "$cfg" | curl -sS --max-time 35 -K - -w $'\n%{http_code}' 2>/dev/null)" || return 1
  code="${out##*$'\n'}"
  TG_RESP="${out%$'\n'*}"
  [[ "$code" =~ ^[0-9]{3}$ ]] && TG_CODE="$code"
  [[ "$code" == 200 ]] || return 1
  [[ "$(printf '%s' "$TG_RESP" | squad_jq -r '.ok // false' 2>/dev/null)" == true ]]
}

# send_msg HEADER_LABEL PREFIX TEXT [MAP_LABEL] [ACTIONS_SPEC]: HTML message(s) to the paired
# chat, split below Telegram's 4096-character limit. Each sent message id is
# remembered with MAP_LABEL so a reply to it can be routed. When ACTIONS_SPEC is
# "reply:<label>" or "waiting:<label>", inline quick-action buttons are attached
# to the last chunk.
send_msg() {
  local header="$1" prefix="$2" text="$3" map_label="${4:-}" actions_spec="${5:-}" raw="${6:-0}"
  local actions_kind="" actions_label="" body message_id ok=0
  # Nothing leaves the laptop unredacted, whichever path queued it.
  header="$(tg_redact "$header")"
  text="$(tg_redact "$text")"
  if [[ "$actions_spec" == *:* ]]; then
    actions_kind="${actions_spec%%:*}"
    actions_label="${actions_spec#*:}"
    # Telegram caps callback_data at 64 bytes; skip buttons if label is too long.
    if ((${#actions_label} > 45)); then
      actions_kind=""
      actions_label=""
    fi
  fi
  TG_SENT=0
  while IFS= read -r body; do
    [[ -n "$body" ]] || continue
    if tg_api sendMessage "$body"; then
      ok=1
      TG_SENT=$((TG_SENT + 1))
      if [[ -n "$map_label" ]]; then
        message_id="$(printf '%s' "$TG_RESP" | squad_jq -r '.result.message_id // empty')"
        [[ "$message_id" =~ ^[0-9]+$ ]] && remember_message "$message_id" "$map_label"
      fi
    else
      return 1
    fi
  done < <(squad_jq -nrc --arg chat "$chat_id" --arg label "$header" --arg prefix "$prefix" \
    --arg text "$text" --arg akind "$actions_kind" --arg alabel "$actions_label" --arg raw "$raw" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    def chunks($n):
      if length <= $n then [.]
      else (.[0:$n] | sub("&[a-z]*$"; "")) as $c | [$c] + (.[($c | length):] | chunks($n)) end;
    def markup:
      if $akind == "waiting" then
        {inline_keyboard: [
          [{text: "✓ Yes (y)", callback_data: ("act:yes:" + $alabel)},
           {text: "✗ No (n)", callback_data: ("act:no:" + $alabel)}],
          [{text: "📝 Tóm tắt", callback_data: ("act:summary:" + $alabel)},
           {text: "⏹ Dừng (Esc)", callback_data: ("act:esc:" + $alabel)}]
        ]}
      elif $akind == "reply" then
        {inline_keyboard: [
          [{text: "▶ Tiếp tục", callback_data: ("act:continue:" + $alabel)},
           {text: "📝 Tóm tắt", callback_data: ("act:summary:" + $alabel)}],
          [{text: "⏹ Dừng (Esc)", callback_data: ("act:esc:" + $alabel)},
           {text: "📋 /list", callback_data: "act:list"}]
        ]}
      elif $akind == "summary" then
        {inline_keyboard: [
          [{text: "▶ Tiếp tục", callback_data: ("act:continue:" + $alabel)},
           {text: "📄 Xem thêm (/read)", callback_data: ("act:read:" + $alabel)}],
          [{text: "⏹ Dừng (Esc)", callback_data: ("act:esc:" + $alabel)},
           {text: "📋 /list", callback_data: "act:list"}]
        ]}
      elif $akind == "opened" then
        {inline_keyboard: [
          [{text: "📝 Tóm tắt", callback_data: ("act:summary:" + $alabel)},
           {text: "📋 /list", callback_data: "act:list"}],
          [{text: "⏹ Dừng (Esc)", callback_data: ("act:esc:" + $alabel)},
           {text: "🗑 Đóng tab", callback_data: ("act:askclose:" + $alabel)}]
        ]}
      elif $akind == "confirm_close" then
        {inline_keyboard: [
          [{text: "🗑 Xác nhận đóng", callback_data: ("act:closeyes:" + $alabel)},
           {text: "✗ Hủy", callback_data: ("act:closeno:" + $alabel)}]
        ]}
      elif $akind == "worker" then
        {inline_keyboard: [
          [{text: "📝 Tóm tắt", callback_data: ("act:summary:" + $alabel)},
           {text: "📋 /list", callback_data: "act:list"}]
        ]}
      else null end;
    def fmt_body:
      if ($akind == "reply" or $akind == "waiting" or $akind == "worker" or $akind == "summary") then
        gsub("(?m)^(?<b>[•-] )(?<h>[^:\n]{2,48}:)"; "\(.b)<b>\(.h)</b>")
      else . end;
    ((if $label == "" then "" else "<b>" + ($label | esc) + "</b>\n" end)
      + (if $prefix == "" then "" else ($prefix | esc) + " " end)
      + ((if $raw == "1" then $text else ($text | esc) end) | fmt_body)
    | chunks(4000)) as $all
    | (markup) as $mk
    | range(0; $all | length) as $i
    | {chat_id: $chat, text: $all[$i], parse_mode: "HTML", disable_web_page_preview: true}
      + (if ($mk != null and $i == (($all | length) - 1)) then {reply_markup: $mk} else {} end)')
  ((ok == 1))
}

reply() { send_msg "" "" "$1" "${2:-}" || log "send-failed reply"; }

# reply_pre TEXT: monospace (<pre>) reply. TEXT is escaped here, so callers pass raw text.
reply_pre() {
  local body
  body="$(printf '%s' "${1:-}" | squad_jq -Rrs 'gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")')"
  send_msg "" "" "<pre>$body</pre>" "" "" 1 || log "send-failed reply-pre"
}

remember_message() {
  local file="$state_dir/msgmap"
  printf '%s\t%s\n' "$1" "$2" >>"$file"
  if (($(wc -l <"$file") > 200)); then
    tail -n 200 "$file" >"$file.tmp" && mv "$file.tmp" "$file"
  fi
}

# ---------------------------------------------------------------- managers

managers=()   # compact registry JSON, live and not excluded
entry_key() {
  printf '%s' "$1" | squad_jq -r '(.key // (.pid | tostring))' 2>/dev/null
}

alias_file() { printf '%s/aliases.tsv\n' "$state_dir"; }

alias_get() {
  local key="$1" file
  file="$(alias_file)"
  [[ -f "$file" ]] || return 0
  awk -F '\t' -v k="$key" '$1 == k { v = $2 } END { print v }' "$file" 2>/dev/null || true
}

alias_set() {
  local key="$1" name="$2" file tmp
  file="$(alias_file)"
  (umask 077 && touch "$file") || return 1
  tmp="$file.tmp.$$"
  awk -F '\t' -v k="$key" '$1 != k' "$file" 2>/dev/null >"$tmp" || true
  if [[ -n "$name" ]]; then
    printf '%s\t%s\n' "$key" "$name" >>"$tmp"
  fi
  mv "$tmp" "$file"
}

herdr_context_hint() {
  local pane_id="$1" agent="$2" title="$3" workspace="$4" raw clean prompt summary base
  if [[ -n "$pane_id" ]] && command -v herdr >/dev/null 2>&1; then
    raw="$(run_limited 1 herdr pane read "$pane_id" --source recent-unwrapped --lines 240 --format text || true)"
    if [[ -n "$raw" ]]; then
      # Normalize NBSP (U+00A0, used by Claude Code after ❯) to plain space before matching.
      clean="$(tg_sanitize "$raw" 24000 | sed $'s/\xc2\xa0/ /g')"
      prompt="$(printf '%s\n' "$clean" | awk '
        /^[[:space:]]*(❯|>)[[:space:]]+[^[:space:]]/ {
          s = $0
          sub(/^[[:space:]]*(❯|>)[[:space:]]+/, "", s)
          sub(/^\[telegram\][[:space:]]*/, "", s)
          gsub(/\[Image #[0-9]+\][[:space:]]*/, "", s)
          gsub(/[[:space:]]+/, " ", s)
          sub(/[[:space:]]+$/, "", s)
          if (length(s) > 0 && s !~ /^\/[A-Za-z0-9._-]+$/) last = s
        }
        END { print last }' | tr -d '\000-\037\177' |
        squad_jq -Rr 'if length > 64 then (.[0:63] | sub(" [^ ]*$"; "")) + "…" else . end' 2>/dev/null || true)"
      if [[ -n "$prompt" ]]; then
        printf '> %s' "$prompt"
        return 0
      fi
      # When a Claude session compacts or runs a long autonomous chain, no recent prompt
      # remains in scrollback while terminal_title stays stuck on the first topic of the
      # session. Extract the latest active status/reply line from the pane instead.
      if [[ "$agent" == claude || -z "$title" || "$title" == "$agent"* ]]; then
        summary="$(printf '%s\n' "$clean" | awk '
          function is_rule(s) { return (s ~ /^[[:space:]]*(─|━|═|-){6,}[[:space:]]*$/) }
          function is_noise(s) {
            return (s ~ /^[[:space:]]*$/ || is_rule(s) ||
                    s ~ /^[[:space:]]*(❯|>)[[:space:]]*$/ ||
                    s ~ /^[[:space:]]*(✻|✳|⎿|⏵|⚠|✔|\[Opus |\[Sonnet |\[Haiku |Context |Usage |squad:|esc to |Type your message|Press .* to |ctrl\+|shift\+tab)/ ||
                    s ~ /^[[:space:]]*● \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]/ ||
                    s ~ /^[[:space:]]*⏺ Background command/ ||
                    s ~ /^[[:space:]]*[A-Za-z0-9._-]+ · (Bash|Read|Edit|Write|Grep|Glob|Web|Task) /)
          }
          { L[NR] = $0 }
          END {
            end = NR
            lo = (NR > 30 ? NR - 30 : 1)
            for (i = NR; i >= lo; i--) {
              if (L[i] ~ /^[[:space:]]*(❯|>)[[:space:]]*$/) { end = i - 1; break }
            }
            # Prefer the first prose line of the latest reply block (right before ✻ or end),
            # falling back to the latest non-background ⏺ action heading.
            prose = ""; heading = ""
            for (i = end; i >= 1 && i >= end - 80; i--) {
              s = L[i]
              if (is_noise(s)) {
                if (prose != "") break
                continue
              }
              if (s ~ /^[[:space:]]*⏺[[:space:]]+/) {
                if (prose != "") break
                if (heading == "") {
                  h = s
                  sub(/^[[:space:]]*⏺[[:space:]]+/, "", h)
                  gsub(/[[:space:]]+/, " ", h); sub(/[[:space:]]+$/, "", h)
                  if (length(h) >= 4) heading = h
                }
                continue
              }
              # Skip deeply indented wrapped continuations / bullet sub-items when a header exists above.
              t = s
              gsub(/[[:space:]]+/, " ", t); sub(/^[[:space:]]+/, "", t); sub(/[[:space:]]+$/, "", t)
              if (t ~ /^(\$|http|\/Users\/|\/private\/|\/tmp\/)/) continue
              if (length(t) >= 4) prose = t
            }
            out = (prose != "" ? prose : heading)
            sub(/:$/, "", out)
            print out
          }' | tr -d '\000-\037\177' |
          squad_jq -Rr 'if length > 64 then (.[0:63] | sub(" [^ ]*$"; "")) + "…" else . end' 2>/dev/null || true)"
        if [[ -n "$summary" ]]; then
          printf '%s' "$summary"
          return 0
        fi
      fi
    fi
  fi
  if [[ -n "$title" && "$title" != "$agent"* ]]; then
    printf '%s' "$title" | squad_jq -Rr 'if length > 64 then (.[0:63] | sub(" [^ ]*$"; "")) + "…" else . end' 2>/dev/null || printf '%s' "$title"
    return 0
  fi
  base="${workspace##*/}"
  [[ -z "$base" ]] || printf '(%s)' "$base"
}

load_managers() {
  local line workspace seen_herdr=$'\n' pane_kind pane_id herdr_sock herdr_json tabs_json panes_json key custom
  managers=()
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    workspace="$(printf '%s' "$line" | squad_jq -r '.workspace // ""')"
    tg_workspace_excluded "$workspace" && continue
    pane_kind="$(printf '%s' "$line" | squad_jq -r '.pane.kind // ""')"
    if [[ "$pane_kind" == herdr ]]; then
      pane_id="$(printf '%s' "$line" | squad_jq -r '.pane.id // ""')"
      [[ -z "$pane_id" ]] || seen_herdr+="$pane_id"$'\n'
    fi
    key="$(entry_key "$line")"
    custom="$(alias_get "$key")"
    if [[ -z "$custom" && "$pane_kind" == herdr && -n "${pane_id:-}" ]]; then
      custom="$(alias_get "herdr:$pane_id")"
    fi
    if [[ -n "$custom" ]]; then
      line="$(printf '%s' "$line" | squad_jq -c --arg a "$custom" '. + {orig_label: .label, label: $a}')"
    fi
    managers+=("$line")
  done < <(tg_registry_list)

  # Auto-discover every live agent running in herdr on this machine (opt out with SQUAD_TELEGRAM_HERDR_DISCOVER=0).
  if [[ "${SQUAD_TELEGRAM_HERDR_DISCOVER:-1}" != 0 ]] && command -v herdr >/dev/null 2>&1; then
    herdr_sock="${HERDR_SOCKET:-${XDG_CONFIG_HOME:-$HOME/.config}/herdr/herdr.sock}"
    if [[ -S "$herdr_sock" || "${SQUAD_TELEGRAM_HERDR_DISCOVER:-}" == force ]]; then
      herdr_json="$(run_limited 2 herdr agent list || true)"
      if [[ -n "$herdr_json" ]]; then
        tabs_json="$(run_limited 1 herdr tab list || true)"
        [[ -n "$tabs_json" ]] && printf '%s' "$tabs_json" | squad_jq -e '.result.tabs' >/dev/null 2>&1 || tabs_json='{"result":{"tabs":[]}}'
        panes_json="$(run_limited 1 herdr pane list || true)"
        [[ -n "$panes_json" ]] && printf '%s' "$panes_json" | squad_jq -e '.result.panes' >/dev/null 2>&1 || panes_json='{"result":{"panes":[]}}'
        while IFS= read -r line || [[ -n "$line" ]]; do
          [[ -n "$line" ]] || continue
          pane_id="$(printf '%s' "$line" | squad_jq -r '.pane.id // ""')"
          [[ -n "$pane_id" ]] || continue
          [[ "$seen_herdr" != *$'\n'"$pane_id"$'\n'* ]] || continue
          workspace="$(printf '%s' "$line" | squad_jq -r '.workspace // ""')"
          tg_workspace_excluded "$workspace" && continue
          key="herdr:$pane_id"
          custom="$(alias_get "$key")"
          if [[ -n "$custom" ]]; then
            line="$(printf '%s' "$line" | squad_jq -c --arg a "$custom" '. + {label: $a}')"
          fi
          seen_herdr+="$pane_id"$'\n'
          managers+=("$line")
        done < <(printf '%s' "$herdr_json" | squad_jq -c --argjson tabs "$tabs_json" --argjson panes "$panes_json" '
          (reduce ($tabs.result.tabs[]?) as $t ({}; .[$t.tab_id] = ($t.label // ""))) as $tabmap
          | (reduce ($panes.result.panes[]?) as $p ({}; .[$p.pane_id] = ($p.label // ""))) as $panemap
          | .result.agents[]?
          | select((.pane_id | type) == "string" and (.pane_id | length) > 0)
          | ($panemap[.pane_id] // "") as $plbl
          | ($tabmap[.tab_id // ""] // "") as $tlbl
          | (if ($plbl | length) > 0 and ($plbl | test("^[0-9]+$") | not) then ($plbl | gsub("[[:space:]]+"; "-"))
             elif ($tlbl | length) > 0 and ($tlbl | test("^[0-9]+$") | not) then ($tlbl | gsub("[[:space:]]+"; "-"))
             else ("herdr/" + .pane_id) end) as $chosen
          | {
              key: ("herdr:" + .pane_id),
              pid: 0,
              source: "herdr-auto",
              label: $chosen,
              orig_label: ("herdr/" + .pane_id),
              agent: (.agent // "agent"),
              status: (.agent_status // "unknown"),
              title: (.terminal_title_stripped // ""),
              workspace: (.foreground_cwd // .cwd // ""),
              pane: {kind: "herdr", id: .pane_id, socket: ""}
            }' 2>/dev/null || true)
      fi
    fi
  fi
}

jf() { printf '%s' "$1" | squad_jq -r "$2" 2>/dev/null; }

# Runs a command with output captured, giving up after $1 seconds.
run_limited() {
  local limit="$1" out i pid
  shift
  out="$(mktemp "$state_dir/.run.XXXXXX")" || return 1
  "$@" >"$out" 2>/dev/null </dev/null &
  pid=$!
  for ((i = 0; i < limit * 10; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  cat "$out"
  rm -f "$out"
}

# Like run_limited, but keeps stderr and returns the command's status (124 on timeout).
run_limited_output() {
  local limit="$1" out i pid rc=0 timed_out=0
  shift
  out="$(mktemp "$state_dir/.run.XXXXXX")" || return 1
  "$@" >"$out" 2>&1 </dev/null &
  pid=$!
  for ((i = 0; i < limit * 10; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    timed_out=1
  fi
  wait "$pid" 2>/dev/null || rc=$?
  ((timed_out == 0)) || rc=124
  cat "$out"
  rm -f "$out"
  return "$rc"
}

# One line per herdr pane: pane_id<TAB>tab_label<TAB>title<TAB>agent_status. Fetches pane/tab lists once.
herdr_pane_labels() {
  local panes_json tabs_json
  panes_json="$(run_limited 2 herdr pane list || true)"
  [[ -n "$panes_json" ]] && printf '%s' "$panes_json" | squad_jq -e '.result.panes' >/dev/null 2>&1 || panes_json='{"result":{"panes":[]}}'
  tabs_json="$(run_limited 2 herdr tab list || true)"
  [[ -n "$tabs_json" ]] && printf '%s' "$tabs_json" | squad_jq -e '.result.tabs' >/dev/null 2>&1 || tabs_json='{"result":{"tabs":[]}}'
  printf '%s' "$panes_json" | squad_jq -r --argjson tabs "$tabs_json" '
    (reduce ($tabs.result.tabs[]?) as $t ({}; .[$t.tab_id] = ($t.label // ""))) as $tabmap
    | .result.panes[]?
    | select((.pane_id | type) == "string" and (.pane_id | length) > 0)
    | (($tabmap[.tab_id // ""] // "") | gsub("[[:cntrl:]]"; "") | gsub("[[:space:]]+"; " ") | sub("^ +"; "") | sub(" +$"; "")) as $lbl
    | (if ($lbl | length) > 0 and ($lbl | test("^[0-9]+$") | not) then $lbl else "" end) as $tab
    | ((.terminal_title_stripped // "") | gsub("[[:cntrl:]]"; "") | gsub("[[:space:]]+"; " ") | sub("^ +"; "") | sub(" +$"; "")) as $raw
    | (if ($raw | length) > 60 then ($raw[0:59] + "…") else $raw end) as $title
    | ((.agent_status // "") | gsub("[[:cntrl:]]"; "") | gsub("[[:space:]]+"; " ") | sub("^ +"; "") | sub(" +$"; "")) as $status
    | "\(.pane_id)\t\($tab)\t\($title)\t\($status)"
  ' 2>/dev/null || true
}

cmd_list() {
  local n=0 entry label kind workspace key source agent status title workers text="" listing=""
  local seen_ws=$'\n' line uline ids block running in_unmerged widx pane_id herdr_panes="" need_herdr=0
  local ws_count=0 all_ws=1 single_ws="" single_ws_ok=0 multi_ws=0 display base suffix name title_text candidate dot
  local tab_lbl pane_title pane_status row hint extra name_html w_hdr wline wid wengine wrole wpid_tag wpid_num wtitle i
  local -a ws_paths ws_outputs lines
  tg_list_esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
  tg_list_dot() {
    case "${1:-}" in
      working) printf '🟢' ;;
      blocked) printf '🟡' ;;
      idle|done) printf '⚪' ;;
      *) printf '⚫' ;;
    esac
  }
  tg_list_ws_display() {
    local d="$1"
    if [[ -n "${HOME:-}" ]]; then
      if [[ "$d" == "$HOME" ]]; then
        d="~"
      elif [[ "$d" == "$HOME/"* ]]; then
        d="~/${d#"$HOME/"}"
      fi
    fi
    printf '%s' "$d"
  }
  load_managers
  if ((${#managers[@]} == 0)); then
    reply "No managers running. Start squad-devkit inside herdr or tmux."
    return
  fi
  for entry in "${managers[@]}"; do
    workspace="$(jf "$entry" '.workspace // ""')"
    if [[ -z "$workspace" ]]; then
      all_ws=0
    elif [[ "$seen_ws" != *$'\n'"$workspace"$'\n'* ]]; then
      seen_ws="$seen_ws$workspace"$'\n'
      ws_count=$((ws_count + 1))
      single_ws="$workspace"
    fi
    if [[ "$(jf "$entry" '.pane.kind // ""')" == herdr && "$(jf "$entry" '.source // ""')" != herdr-auto ]] && command -v herdr >/dev/null 2>&1; then
      need_herdr=1
    fi
  done
  if ((ws_count == 1 && all_ws)); then
    single_ws_ok=1
  else
    multi_ws=1
  fi
  if ((need_herdr)); then
    herdr_panes="$(herdr_pane_labels)"
  fi
  seen_ws=$'\n'
  for entry in "${managers[@]}"; do
    n=$((n + 1))
    label="$(jf "$entry" .label)"
    kind="$(jf "$entry" .pane.kind)"
    workspace="$(jf "$entry" '.workspace // ""')"
    key="$(entry_key "$entry")"
    source="$(jf "$entry" '.source // ""')"
    listing="$listing$key"$'\t'"$label"$'\n'
    base="${workspace##*/}"
    suffix=""
    if ((multi_ws)) && [[ -n "$base" ]]; then
      suffix=" · $(tg_list_esc "$base")"
    fi
    if [[ "$source" == herdr-auto ]]; then
      agent="$(jf "$entry" '.agent // "agent"')"
      status="$(jf "$entry" '.status // "unknown"')"
      title="$(jf "$entry" '.title // ""' | tr -d '\000-\037\177')"
      hint="$(herdr_context_hint "$(jf "$entry" '.pane.id // ""')" "$agent" "$title" "$workspace")"
      [[ -n "$hint" ]] || hint="$title"
      name="$label"
      candidate="$hint"
      dot="$(tg_list_dot "$status")"
      title_text=""
      if [[ -n "$candidate" && "$candidate" != "$name" ]] && [[ "$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')" != "claude code" ]]; then
        title_text="$(tg_list_esc "$candidate")"
      fi
      name_html="<b>$(tg_list_esc "$name")</b>"
      if [[ -n "$title_text" ]]; then
        lines+=("$dot $n. $name_html — $title_text$suffix")
      else
        lines+=("$dot $n. $name_html$suffix")
      fi
      continue
    fi
    [[ "$kind" != none ]] || kind="not reachable"
    tab_lbl=""; pane_title=""; pane_status=""; row=""
    if [[ "$kind" == herdr ]]; then
      pane_id="$(jf "$entry" '.pane.id // ""')"
      if [[ -n "$pane_id" && -n "$herdr_panes" ]]; then
        row="$(printf '%s\n' "$herdr_panes" | awk -F '\t' -v id="$pane_id" '$1 == id { printf "%s\037%s\037%s", $2, $3, $4; exit }')"
        if [[ -n "$row" ]]; then
          IFS=$'\037' read -r tab_lbl pane_title pane_status <<<"$row"
        fi
      fi
    fi
    name="$label"
    if [[ -n "$tab_lbl" ]]; then
      name="$tab_lbl"
    elif [[ -n "$base" && "$name" == "$base/"* ]]; then
      name="${name#"$base/"}"
    fi
    candidate="$pane_title"
    dot="$(tg_list_dot "$pane_status")"
    title_text=""
    if [[ -n "$candidate" && "$candidate" != "$name" ]] && [[ "$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')" != "claude code" ]]; then
      title_text="$(tg_list_esc "$candidate")"
    fi
    extra=""
    if [[ "$kind" != herdr ]]; then
      extra=" · $(tg_list_esc "$kind")"
    fi
    name_html="<b>$(tg_list_esc "$name")</b>"
    if [[ -n "$title_text" ]]; then
      lines+=("$dot $n. $name_html$extra — $title_text$suffix")
    else
      lines+=("$dot $n. $name_html$extra$suffix")
    fi
    if [[ -n "$workspace" && "$seen_ws" != *$'\n'"$workspace"$'\n'* ]]; then
      seen_ws="$seen_ws$workspace"$'\n'
      workers="$(run_limited 15 bash -c 'cd "$1" && "$2" --list' _ "$workspace" "$script_dir/squad-worker.sh" |
        tr -d '\000-\010\013-\037\177' | cut -c 1-200 || true)"
      ws_paths+=("$workspace")
      ws_outputs+=("$workers")
    fi
  done
  printf '%s' "$listing" >"$state_dir/lastlist"
  text="<b>📋 $n manager</b>"
  if ((single_ws_ok)); then
    text="$text · $(tg_list_esc "$(tg_list_ws_display "$single_ws")")"
  fi
  text="$text"$'\n\n'"${lines[0]}"
  for ((i = 1; i < ${#lines[@]}; i++)); do
    text="$text"$'\n'"${lines[$i]}"
  done
  for ((widx = 0; widx < ${#ws_paths[@]}; widx++)); do
    workers="${ws_outputs[$widx]}"
    [[ -n "$workers" ]] || continue
    workspace="${ws_paths[$widx]}"
    display="$(tg_list_ws_display "$workspace")"
    block="" running=0 in_unmerged=0 ids=""
    while IFS= read -r line; do
      if [[ "$line" == "Unmerged worktrees"* ]]; then
        in_unmerged=1
        continue
      fi
      if ((in_unmerged)); then
        uline="${line#"${line%%[![:space:]]*}"}"
        [[ -n "$uline" ]] || continue
        uline="${uline%% *}"
        ids="${ids:+$ids, }$uline"
      elif ((running < 5)); then
        read -r wid wengine wrole wpid_tag wpid_num wtitle <<<"$line" || true
        [[ "$wpid_tag" == "pid" ]] || continue
        wline="• $(tg_list_esc "$wid") · $(tg_list_esc "$wengine") · $(tg_list_esc "$wrole")"
        if [[ -n "$wtitle" && "$wtitle" != "Goal" ]]; then
          wline="$wline — $(tg_list_esc "$wtitle")"
        fi
        block="$block$wline"$'\n'
        running=$((running + 1))
      fi
    done <<<"$workers"
    if [[ -n "$ids" ]]; then
      block="$block<b>🧩 Chưa merge:</b> $(tg_list_esc "$ids")"$'\n'
    fi
    [[ -n "$block" ]] || continue
    w_hdr="<b>⚙️ Worker đang chạy ($running)</b>"
    if ((multi_ws)); then
      w_hdr="$w_hdr · $(tg_list_esc "$display")"
    fi
    text="$text"$'\n\n'"$w_hdr"$'\n'"${block%$'\n'}"
  done
  send_msg "" "" "$text" "" "" 1 || log "send-failed reply"
  log "list managers=$n"
}

# cmd_plan [SLUG]: /plan lists plan bundles, /plan <slug> shows that bundle's
# status table. Same workspace rules as `squad-devkit plan`.
cmd_plan() {
  local slug="${1:-}" workspace out rc=0
  workspace="${SQUAD_DEVKIT_WORKSPACE:-$HOME/.squad-devkit}"
  if [[ -n "$slug" && ! "$slug" =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]]; then
    reply "Invalid plan name."
    return 0
  fi
  if [[ -n "$slug" ]]; then
    out="$(SQUAD_DEVKIT_WORKSPACE="$workspace" run_limited_output 20 "$script_dir/squad-devkit.sh" plan status "$slug")" || rc=$?
  else
    out="$(SQUAD_DEVKIT_WORKSPACE="$workspace" run_limited_output 20 "$script_dir/squad-devkit.sh" plan list)" || rc=$?
    out="$(printf '%s\n' "$out" | head -n 10)"
  fi
  if ((rc != 0)); then
    out="${out%%$'\n'*}"
    reply "Could not read the plan:${out:+ $out}"
    log "plan-failed slug=${slug:-list} rc=$rc"
    return 0
  fi
  [[ -n "$slug" || -n "${out//[[:space:]]/}" ]] || {
    reply "No plan bundles yet."
    return 0
  }
  out="$(printf '%s' "$out" | squad_jq -Rrs 'if length > 3500 then .[0:3480] + "\n… (truncated)" else . end')"
  reply_pre "$out"
  log "plan slug=${slug:-list}"
}

# resolve_target TARGET [exact]: sets `found` to the live manager's JSON; replies
# and returns 1 when TARGET is unknown or ambiguous. Numbers refer to the last
# /list. Prefix matching is for /to only: with "exact" (reply routing) the label
# must match in full, so a dead proj/manager-1 never reaches proj/manager-10.
found=""
resolve_target() {
  local target="$1" mode="${2:-}" key entry matches=0 exact=0 label orig pane_id hit="" exact_hit=""
  local t_low l_low o_low p_low t_norm l_norm
  found=""
  load_managers
  if [[ "$mode" != exact && "$target" =~ ^[0-9]+$ ]]; then
    key="$(sed -n "${target}p" "$state_dir/lastlist" 2>/dev/null | cut -f1)"
    if [[ -z "$key" ]]; then
      [[ "$mode" == shortcut ]] && return 2
      reply "Unknown number. Send /list first."
      return 1
    fi
    for entry in ${managers[@]+"${managers[@]}"}; do
      [[ "$(entry_key "$entry")" == "$key" ]] && { found="$entry"; return 0; }
    done
    [[ "$mode" == shortcut ]] && return 2
    reply "That manager is gone. Send /list."
    return 1
  fi
  t_low="$(printf '%s' "$target" | tr '[:upper:]' '[:lower:]')"
  t_norm="${t_low//_/-}"
  for entry in ${managers[@]+"${managers[@]}"}; do
    label="$(jf "$entry" .label)"
    orig="$(jf "$entry" '.orig_label // ""')"
    pane_id="$(jf "$entry" '.pane.id // ""')"
    if [[ "$label" == "$target" ]] || [[ -n "$orig" && "$orig" == "$target" ]] ||
      [[ "$mode" != exact && -n "$pane_id" && "$pane_id" == "$target" ]]; then
      exact=$((exact + 1))
      exact_hit="$entry"
      continue
    fi
    if [[ "$mode" != exact ]]; then
      l_low="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')"
      l_norm="${l_low//_/-}"
      o_low="$(printf '%s' "$orig" | tr '[:upper:]' '[:lower:]')"
      p_low="$(printf '%s' "$pane_id" | tr '[:upper:]' '[:lower:]')"
      if [[ "$l_low" == "$t_low" || "$l_norm" == "$t_norm" ]] || [[ -n "$o_low" && "$o_low" == "$t_low" ]] || [[ -n "$p_low" && "$p_low" == "$t_low" ]]; then
        exact=$((exact + 1))
        exact_hit="$entry"
      elif [[ "$l_low" == "$t_low"* || "$l_norm" == "$t_norm"* ]] || [[ -n "$o_low" && "$o_low" == "$t_low"* ]]; then
        matches=$((matches + 1))
        hit="$entry"
      fi
    fi
  done
  if ((exact == 1)); then
    found="$exact_hit"
  elif [[ "$mode" == exact && $exact -eq 0 ]]; then
    reply "$target is no longer running."
    return 1
  elif ((exact > 1 || (exact == 0 && matches > 1))); then
    reply "More than one manager matches. Use the number from /list."
    return 1
  elif ((matches == 1)); then
    found="$hit"
  else
    [[ "$mode" == shortcut ]] && return 2
    reply "No manager matches. Send /list."
    return 1
  fi
}

# deliver MANAGER_JSON TEXT: types TEXT into the manager's pane.
deliver() {
  local entry="$1" text="$2" label kind id socket pid source
  label="$(jf "$entry" .label)"
  kind="$(jf "$entry" .pane.kind)"
  id="$(jf "$entry" .pane.id)"
  socket="$(jf "$entry" .pane.socket)"
  pid="$(jf "$entry" .pid)"
  source="$(jf "$entry" '.source // ""')"
  if [[ "$kind" == none ]]; then
    reply "$label is not reachable: start squad-devkit inside herdr or tmux"
    return 1
  fi
  if [[ "$source" != herdr-auto ]]; then
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || { reply "$label is no longer running."; return 1; }
  fi
  # A bare answer to a prompt ("1", "y", "no") goes in as typed, so a permission
  # prompt accepts it; everything else is marked as coming from Telegram.
  local payload="[telegram] $text"
  [[ "$text" =~ ^([1-9]|y|n|yes|no|Y|N)$ ]] && payload="$text"
  case "$kind" in
    herdr)
      if [[ ! "$id" =~ ^[A-Za-z0-9._:-]+$ || "$id" == -* ]]; then reply "$label has an invalid pane."; return 1; fi
      herdr pane send-text "$id" "$payload" >/dev/null 2>&1 &&
        herdr pane send-keys "$id" Enter >/dev/null 2>&1 || { reply "Could not send to $label."; return 1; }
      ;;
    tmux)
      if [[ ! "$id" =~ ^%[0-9]+$ ]]; then reply "$label has an invalid pane."; return 1; fi
      local tmux_args=()
      [[ -z "$socket" ]] || tmux_args=(-S "$socket")
      tmux ${tmux_args[@]+"${tmux_args[@]}"} send-keys -t "$id" -l "$payload" >/dev/null 2>&1 &&
        tmux ${tmux_args[@]+"${tmux_args[@]}"} send-keys -t "$id" Enter >/dev/null 2>&1 || { reply "Could not send to $label."; return 1; }
      ;;
    *) reply "$label has an unknown pane kind."; return 1 ;;
  esac
  log "inject kind=$kind label=$label"
  if [[ "$kind" == herdr && "$source" == herdr-auto ]]; then
    watch_herdr_pane "$id" "$label" || true
  fi
  reply "→ $label" "$label"
}

# Watch a herdr-auto pane after sending a Telegram prompt so the daemon
# automatically captures and sends a concise summary + next-step buttons once
# the agent finishes its turn (working -> idle/done/blocked).
watch_herdr_pane() {
  local pane_id="$1" label="$2" safe dir seq=0 now herdr_json
  safe="$(printf '%s' "$pane_id" | tr -c 'A-Za-z0-9._-' '_')"
  dir="$state_dir/watch"
  (umask 077 && mkdir -p "$dir") || return 1
  now="$(date +%s)"
  herdr_json="$(run_limited 2 herdr agent list || true)"
  if [[ -n "$herdr_json" ]]; then
    seq="$(printf '%s' "$herdr_json" | squad_jq -r --arg id "$pane_id" \
      '[.result.agents[]? | select(.pane_id == $id) | .state_change_seq // 0][0] // 0' 2>/dev/null || echo 0)"
    [[ "$seq" =~ ^[0-9]+$ ]] || seq=0
  fi
  squad_jq -nc --arg pane_id "$pane_id" --arg label "$label" \
    --argjson sent_at "$now" --argjson baseline_seq "$seq" --argjson seen_working 0 \
    '{pane_id: $pane_id, label: $label, sent_at: $sent_at, baseline_seq: $baseline_seq, seen_working: $seen_working}' \
    >"$dir/$safe.watch" 2>/dev/null
}

# Extract the clean assistant reply from a pane (stripping TUI input box,
# background task widgets, Claude/agy tool trace lines, and redundant indent).
# Optional args: MAX_LINES (0 = unlimited), MAX_CHARS (default 2200).
extract_herdr_summary() {
  local clean after max_lines="${2:-0}" max_chars="${3:-2200}"
  clean="$(tg_sanitize "${1:-}" 16000 | sed $'s/\xc2\xa0/ /g')"
  after="$(printf '%s\n' "$clean" | awk '
    function is_rule(s) { return (s ~ /^[[:space:]]*(─|━|═|-){6,}[[:space:]]*$/) }
    function is_chrome(s) {
      return (s ~ /^[[:space:]]*(esc to cancel|Type your message|Press .* to |⚠ squad-deck:|squad [0-9]+ running|squad:|Context |Usage |\[Opus |\[Sonnet |\[Haiku |ctrl\+|shift\+tab|✔ Update installed)/ ||
              s ~ /^[[:space:]]*(✻|✳|⏵)/ ||
              s ~ /^[[:space:]]*● \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]/ ||
              s ~ /^[[:space:]]*[A-Za-z0-9._-]+ · (Bash|Read|Edit|Write|Grep|Glob|Web|Task) / ||
              s ~ /^[[:space:]]*(❯|>)[[:space:]]*$/)
    }
    function is_tool(s) {
      return (s ~ /^[[:space:]]*○ (Thought|Ran|Running|Read|Edited|Wrote|Checked|Listed|Searched|Updated|Called|Scheduled|Waiting)/ ||
              s ~ /^[[:space:]]*● (Bash|Read|Edit|Write|Grep|Glob|Web|Task|\[[0-9]{2}:[0-9]{2}:[0-9]{2}\])/ ||
              s ~ /^[[:space:]]*⏺ / ||
              s ~ /^[[:space:]]*(⎿|[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⣻⣾⣽⣷⣯⣟⡿]|[0-9]+\/[0-9]+ steps)/ ||
              s ~ /^[[:space:]]*[○●✓] [A-Z][a-z]+ .*\(ctrl\+o/)
    }
    { L[NR] = $0 }
    END {
      # 1. Cut off bottom TUI input box + background task widget + status footer.
      end = NR
      scan_lo = (NR > 30 ? NR - 30 : 1)
      for (i = NR; i >= scan_lo; i--) {
        if (L[i] ~ /^[[:space:]]*(❯|>)[[:space:]]*$/) {
          end = i - 1
          if (end >= 1 && is_rule(L[end])) end--
          break
        }
      }
      while (end >= 1 && (L[end] ~ /^[[:space:]]*$/ || is_rule(L[end]) || is_chrome(L[end]))) end--

      # 2. Locate the start of the latest turn (after the last user prompt line).
      last_prompt = 0
      for (i = 1; i <= end; i++) {
        if (index(L[i], "[telegram]") > 0 || L[i] ~ /^[[:space:]]*(❯|>) [^[:space:]]/) {
          last_prompt = i
        }
      }
      start = (last_prompt > 0 ? last_prompt + 1 : (end > 45 ? end - 44 : 1))
      # If the user prompt wrapped onto subsequent indented lines right before a blank/tool line, skip them.
      if (last_prompt > 0 && L[last_prompt] ~ /^[[:space:]]*(❯|>) /) {
        while (start <= end && L[start] ~ /^  [^•○●-]/ && L[start] !~ /^[[:space:]]*$/) start++
      }

      # 3. Collect clean prose after the last tool trace line in this turn.
      last_tool = start - 1
      for (i = start; i <= end; i++) {
        if (is_tool(L[i])) last_tool = i
      }
      if (last_tool >= start && last_tool < end) {
        has_prose = 0
        for (i = last_tool + 1; i <= end; i++) {
          if (L[i] !~ /^[[:space:]]*$/ && !is_rule(L[i]) && !is_chrome(L[i]) && !is_tool(L[i])) {
            has_prose = 1; break
          }
        }
        if (has_prose) start = last_tool + 1
      }

      # 4. Emit cleaned paragraphs & bullets with normalized indent and max 1 blank line.
      blank = 1
      skip_bg = 0
      in_tool_out = 0
      out_n = 0
      for (i = start; i <= end; i++) {
        s = L[i]
        if (s ~ /^[[:space:]]*● \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]/) { skip_bg = 1; continue }
        if (skip_bg && s ~ /running[[:space:]]*$/) { skip_bg = 0; continue }
        skip_bg = 0
        if (s ~ /^[[:space:]]*⎿/) { in_tool_out = 1; continue }
        if (in_tool_out && s ~ /^     /) { continue }
        in_tool_out = 0
        if (is_rule(s) || is_chrome(s) || is_tool(s)) continue
        sub(/^  /, "", s)
        sub(/[[:space:]]+$/, "", s)
        if (s == "") {
          if (!blank) { out[++out_n] = ""; blank = 1 }
          continue
        }
        out[++out_n] = s
        blank = 0
      }
      while (out_n > 0 && out[out_n] == "") out_n--
      if (max_l > 0 && out_n > max_l) {
        for (i = out_n - max_l + 1; i <= out_n; i++) print out[i]
      } else {
        for (i = 1; i <= out_n; i++) print out[i]
      }
    }' max_l="$max_lines")"
  [[ -n "$after" ]] || after="(chưa có nội dung mới - gõ /read để xem màn hình đầy đủ)"
  tg_sanitize "$after" "$max_chars"
}

check_herdr_watches() {
  local dir="$state_dir/watch" file herdr_json now pane_id label sent_at baseline_seq seen_working
  local info status seq raw summary prefix actions_spec
  local has_watch=0
  [[ -d "$dir" ]] || return 0
  for file in "$dir"/*.watch; do [[ -f "$file" ]] && { has_watch=1; break; }; done
  [[ "$has_watch" == 1 ]] || return 0
  command -v herdr >/dev/null 2>&1 || return 0
  herdr_json="$(run_limited 2 herdr agent list || true)"
  [[ -n "$herdr_json" ]] || return 0
  now="$(date +%s)"
  for file in "$dir"/*.watch; do
    [[ -f "$file" ]] || continue
    pane_id="$(squad_jq -r '.pane_id // ""' "$file" 2>/dev/null || true)"
    label="$(squad_jq -r '.label // ""' "$file" 2>/dev/null || true)"
    sent_at="$(squad_jq -r '.sent_at // 0' "$file" 2>/dev/null || echo 0)"
    baseline_seq="$(squad_jq -r '.baseline_seq // 0' "$file" 2>/dev/null || echo 0)"
    seen_working="$(squad_jq -r '.seen_working // 0' "$file" 2>/dev/null || echo 0)"
    if [[ -z "$pane_id" || -z "$label" ]] || ((now - sent_at > 600)); then
      rm -f "$file"
      continue
    fi
    info="$(printf '%s' "$herdr_json" | squad_jq -r --arg id "$pane_id" \
      '[.result.agents[]? | select(.pane_id == $id) | [(.agent_status // "unknown"), ((.state_change_seq // 0) | tostring)] | @tsv][0] // ""' 2>/dev/null || true)"
    if [[ -z "$info" ]]; then
      rm -f "$file"
      continue
    fi
    status="${info%%$'\t'*}"
    seq="${info#*$'\t'}"
    [[ "$seq" =~ ^[0-9]+$ ]] || seq=0
    if [[ "$status" == working ]]; then
      if ((seen_working == 0)); then
        squad_jq -nc --arg pane_id "$pane_id" --arg label "$label" \
          --argjson sent_at "$sent_at" --argjson baseline_seq "$baseline_seq" --argjson seen_working 1 \
          '{pane_id: $pane_id, label: $label, sent_at: $sent_at, baseline_seq: $baseline_seq, seen_working: $seen_working}' \
          >"$file.tmp" 2>/dev/null && mv "$file.tmp" "$file"
      fi
      continue
    fi
    if [[ "$status" == idle || "$status" == "done" || "$status" == blocked ]] &&
      ((seen_working == 1 || seq > baseline_seq || now - sent_at >= 6)); then
      rm -f "$file"
      if tg_push_content; then
        raw="$(run_limited 3 herdr pane read "$pane_id" --source recent-unwrapped --lines 140 --format text || true)"
        summary="$(extract_herdr_summary "$raw")"
      elif [[ "$status" == blocked ]]; then
        summary="$label needs your input."
      else
        summary="$label finished."
      fi
      if [[ "$status" == blocked ]]; then
        send_msg "$label · ⏳ Cần bạn duyệt" "" "$summary" "$label" "waiting:$label" || log "send-failed herdr-reply"
      else
        send_msg "$label · ✅ Xong" "" "$summary" "$label" "reply:$label" || log "send-failed herdr-reply"
      fi
      log "herdr-reply label=$label status=$status"
    fi
  done
}

# Clean raw terminal screen text for mobile Telegram reading: strips full-width
# divider rules, empty input prompts, and TUI footer/background-task chrome.
clean_screen_for_telegram() {
  local raw="${1:-}" max_lines="${2:-35}"
  tg_sanitize "$raw" 12000 | awk '
    function is_rule(s) {
      return (s ~ /^[[:space:]]*(─|━|═|┄|┈|╌|╍|-|_|=){6,}[[:space:]]*$/ ||
              s ~ /^[[:space:]]*(╭|╮|╰|╯|┌|┐|└|┘|├|┤|┬|┴|┼|─|━|═|│|┃)+[[:space:]]*$/)
    }
    function is_chrome(s) {
      return (s ~ /^[[:space:]]*(esc to cancel|Type your message|Press .* to |⚠ squad-deck:|squad [0-9]+ running|\[Opus |\[Sonnet |\[Haiku |ctrl\+|shift\+tab)/ ||
              s ~ /^[[:space:]]*● \[[0-9]{2}:[0-9]{2}:[0-9]{2}\]/ ||
              s ~ /^[[:space:]]*(❯|>)[[:space:]]*$/)
    }
    {
      line = $0
      sub(/[[:space:]]+$/, "", line)
      if (is_rule(line) || is_chrome(line)) next
      # Shorten any long inline divider runs so they never wrap across mobile lines.
      gsub(/(─|━|═){6,}/, "---", line)
      if (line ~ /^[[:space:]]*$/) {
        if (n > 0 && !prev_blank) { out[++n] = ""; prev_blank = 1 }
        next
      }
      out[++n] = line
      prev_blank = 0
    }
    END {
      while (n > 0 && out[n] == "") n--
      start = (n > max_l ? n - max_l + 1 : 1)
      for (i = start; i <= n; i++) print out[i]
    }' max_l="$max_lines" | squad_jq -Rrs 'if length > 3500 then "…" + .[length - 3499:] else . end' 2>/dev/null
}

# summarize_pane MANAGER_JSON: send a concise summary of the latest result on screen.
summarize_pane() {
  local entry="$1" label kind id socket pid source raw summary
  label="$(jf "$entry" .label)"
  kind="$(jf "$entry" .pane.kind)"
  id="$(jf "$entry" .pane.id)"
  socket="$(jf "$entry" .pane.socket)"
  pid="$(jf "$entry" .pid)"
  source="$(jf "$entry" '.source // ""')"
  if [[ "$source" == herdr-auto ]]; then
    reply "/summary is only available for panes started by squad-devkit."
    return 1
  fi
  if [[ "$kind" == none ]]; then
    reply "$label is not reachable."
    return 1
  fi
  if [[ "$source" != herdr-auto ]]; then
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || { reply "$label is no longer running."; return 1; }
  fi
  case "$kind" in
    herdr)
      if [[ ! "$id" =~ ^[A-Za-z0-9._:-]+$ || "$id" == -* ]]; then reply "$label has an invalid pane."; return 1; fi
      raw="$(run_limited 3 herdr pane read "$id" --source recent-unwrapped --lines 140 --format text || true)"
      ;;
    tmux)
      if [[ ! "$id" =~ ^%[0-9]+$ ]]; then reply "$label has an invalid pane."; return 1; fi
      local tmux_args=()
      [[ -z "$socket" ]] || tmux_args=(-S "$socket")
      raw="$(run_limited 3 tmux ${tmux_args[@]+"${tmux_args[@]}"} capture-pane -p -t "$id" -S -140 || true)"
      ;;
    *) reply "$label has an unknown pane kind."; return 1 ;;
  esac
  summary="$(extract_herdr_summary "$raw" 14 1000)"
  send_msg "$label · 📝 Tóm tắt" "" "$summary" "$label" "summary:$label" || log "send-failed summary"
  log "summary kind=$kind label=$label"
}

# read_pane MANAGER_JSON [LINES]: capture recent screen text from herdr or tmux.
read_pane() {
  local entry="$1" lines="${2:-35}" fetch_lines label kind id socket pid source raw cleaned
  fetch_lines=$((lines * 3))
  ((fetch_lines >= 90)) || fetch_lines=90
  label="$(jf "$entry" .label)"
  kind="$(jf "$entry" .pane.kind)"
  id="$(jf "$entry" .pane.id)"
  socket="$(jf "$entry" .pane.socket)"
  pid="$(jf "$entry" .pid)"
  source="$(jf "$entry" '.source // ""')"
  if [[ "$source" == herdr-auto ]]; then
    reply "/read is only available for panes started by squad-devkit."
    return 1
  fi
  if [[ "$kind" == none ]]; then
    reply "$label is not reachable."
    return 1
  fi
  if [[ "$source" != herdr-auto ]]; then
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || { reply "$label is no longer running."; return 1; }
  fi
  case "$kind" in
    herdr)
      if [[ ! "$id" =~ ^[A-Za-z0-9._:-]+$ || "$id" == -* ]]; then reply "$label has an invalid pane."; return 1; fi
      raw="$(run_limited 3 herdr pane read "$id" --source recent-unwrapped --lines "$fetch_lines" --format text || true)"
      ;;
    tmux)
      if [[ ! "$id" =~ ^%[0-9]+$ ]]; then reply "$label has an invalid pane."; return 1; fi
      local tmux_args=()
      [[ -z "$socket" ]] || tmux_args=(-S "$socket")
      raw="$(run_limited 3 tmux ${tmux_args[@]+"${tmux_args[@]}"} capture-pane -p -t "$id" -S "-$fetch_lines" || true)"
      ;;
    *) reply "$label has an unknown pane kind."; return 1 ;;
  esac
  cleaned="$(clean_screen_for_telegram "$raw" "$lines")"
  [[ -n "$cleaned" ]] || cleaned="(empty screen)"
  send_msg "$label" "" "$cleaned" "$label" "reply:$label" || log "send-failed read"
  log "read kind=$kind label=$label"
}

# send_control_key MANAGER_JSON KEY: send one allowlisted control key (never shell).
send_control_key() {
  local entry="$1" key_name="$2" label kind id socket pid source hkey tkey
  label="$(jf "$entry" .label)"
  kind="$(jf "$entry" .pane.kind)"
  id="$(jf "$entry" .pane.id)"
  socket="$(jf "$entry" .pane.socket)"
  pid="$(jf "$entry" .pid)"
  source="$(jf "$entry" '.source // ""')"
  case "$key_name" in
    Enter | enter) hkey="Enter"; tkey="Enter" ;;
    Esc | esc | Escape | escape) hkey="esc"; tkey="Escape" ;;
    C-c | c-c | Ctrl-c | ctrl-c) hkey="C-c"; tkey="C-c" ;;
    Tab | tab) hkey="Tab"; tkey="Tab" ;;
    Up | up) hkey="Up"; tkey="Up" ;;
    Down | down) hkey="Down"; tkey="Down" ;;
    Space | space) hkey="Space"; tkey="Space" ;;
    *) reply "Allowed keys: Enter, Esc, C-c, Tab, Up, Down, Space."; return 1 ;;
  esac
  if [[ "$kind" == none ]]; then
    reply "$label is not reachable."
    return 1
  fi
  if [[ "$source" != herdr-auto ]]; then
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null || { reply "$label is no longer running."; return 1; }
  fi
  case "$kind" in
    herdr)
      if [[ ! "$id" =~ ^[A-Za-z0-9._:-]+$ || "$id" == -* ]]; then reply "$label has an invalid pane."; return 1; fi
      herdr pane send-keys "$id" "$hkey" >/dev/null 2>&1 || { reply "Could not send key to $label."; return 1; }
      ;;
    tmux)
      if [[ ! "$id" =~ ^%[0-9]+$ ]]; then reply "$label has an invalid pane."; return 1; fi
      local tmux_args=()
      [[ -z "$socket" ]] || tmux_args=(-S "$socket")
      tmux ${tmux_args[@]+"${tmux_args[@]}"} send-keys -t "$id" "$tkey" >/dev/null 2>&1 || { reply "Could not send key to $label."; return 1; }
      ;;
    *) reply "$label has an unknown pane kind."; return 1 ;;
  esac
  log "key kind=$kind label=$label key=$tkey"
  reply "→ $label [$tkey]" "$label"
}

resolve_current() {
  local current candidate
  found=""
  current="$(cat "$state_dir/current" 2>/dev/null || true)"
  [[ -n "$current" ]] || return 1
  load_managers
  for candidate in ${managers[@]+"${managers[@]}"}; do
    if [[ "$(entry_key "$candidate")" == "$current" ]] ||
      [[ "$current" == herdr:* && "$(jf "$candidate" '.pane.kind // ""')" == herdr && "herdr:$(jf "$candidate" '.pane.id // ""')" == "$current" ]]; then
      found="$candidate"
      return 0
    fi
  done
  return 1
}

resolve_by_key() {
  local want="$1" candidate
  found=""
  [[ -n "$want" ]] || return 1
  load_managers
  for candidate in ${managers[@]+"${managers[@]}"}; do
    if [[ "$(entry_key "$candidate")" == "$want" ]] ||
      [[ "$want" == herdr:* && "$(jf "$candidate" '.pane.kind // ""')" == herdr && "herdr:$(jf "$candidate" '.pane.id // ""')" == "$want" ]]; then
      found="$candidate"
      return 0
    fi
  done
  return 1
}

# ---------------------------------------------------------------- /new & /close

# Map an allowlisted agent token to "<display_name>\t<launcher_command>".
# Never interpolates user input into the launcher command.
# claude_launcher: plain claude, or claude with the Telegram guard hook in
# --settings so a tool call can never skip the PreToolUse check silently.
claude_launcher() {
  local settings="$state_dir/guard-settings.json" guard="$script_dir/lib/squad-telegram-guard.sh" quoted
  if [[ "$(cfg_get TELEGRAM_GUARD)" == 0 ]]; then
    printf 'claude'
    return 0
  fi
  if ! (umask 077 && mkdir -p "$state_dir" &&
    squad_jq -n --arg cmd "$guard" \
      '{hooks: {PreToolUse: [{matcher: "*", hooks: [{type: "command", command: $cmd, timeout: 10}]}]}}' >"$settings"); then
    return 1
  fi
  printf -v quoted '%q' "$settings"
  printf 'claude --settings %s' "$quoted"
}

resolve_new_agent() {
  local tok launcher
  tok="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$tok" in
    squad | squad-devkit) printf 'squad-devkit\tsquad-devkit' ;;
    agy | agy-safe) printf 'agy\tagy' ;;
    claude)
      # 2: known agent, but the guard could not be prepared (never fall open).
      launcher="$(claude_launcher)" || return 2
      printf 'claude\t%s' "$launcher"
      ;;
    codex) printf 'codex\tcodex' ;;
    opencode) printf 'opencode\topencode' ;;
    grok) printf 'grok\tgrok' ;;
    *) return 1 ;;
  esac
}

new_project_roots() {
  if [[ -n "${SQUAD_DEVKIT_PROJECT_ROOT:-}" ]]; then
    printf '%s\n' "$SQUAD_DEVKIT_PROJECT_ROOT"
    return 0
  fi
  local root
  for root in "$HOME/Workspace" "$HOME/Projects" "$HOME/Developer" "$HOME/code" "$HOME/src"; do
    [[ -d "$root" ]] && printf '%s\n' "$root"
  done
}

# Resolve a project name or directory for /new. Sets resolved_dir; replies on error.
resolved_dir=""
resolve_new_project() {
  local ref="$1" root marker candidate resolved seen="" search_name suffix_filter=""
  local matches=() filtered=() m ref_low cand_low
  resolved_dir=""
  if [[ -z "$ref" || "$ref" == "-" || "$ref" == "." ]]; then
    resolved_dir="${SQUAD_DEVKIT_GENERAL_WORKSPACE:-$HOME/.squad-devkit}"
    mkdir -p "$resolved_dir" 2>/dev/null || { reply "Could not create general workspace."; return 1; }
    resolved_dir="$(cd "$resolved_dir" && pwd -P)"
    return 0
  fi
  if [[ "$ref" == *".."* ]]; then
    reply "Invalid project path."
    return 1
  fi
  if [[ "$ref" == "~" ]]; then
    ref="${SQUAD_DEVKIT_GENERAL_WORKSPACE:-$HOME/.squad-devkit}"
    mkdir -p "$ref" 2>/dev/null || true
  elif [[ "$ref" == \~/* ]]; then
    ref="$HOME/${ref#\~/}"
  fi
  if [[ -d "$ref" ]]; then
    resolved_dir="$(cd "$ref" && pwd -P)"
    return 0
  fi
  search_name="$ref"
  if [[ "$ref" == */* ]]; then
    if [[ "$ref" == /* ]]; then
      reply "Project directory does not exist: $ref"
      return 1
    fi
    search_name="${ref##*/}"
    suffix_filter="/$ref"
  fi
  ref_low="$(printf '%s' "$search_name" | tr '[:upper:]' '[:lower:]')"
  while IFS= read -r root; do
    [[ -n "$root" && -d "$root" ]] || continue
    while IFS= read -r marker; do
      [[ -n "$marker" ]] || continue
      candidate="$(dirname "$marker")"
      cand_low="$(printf '%s' "$(basename "$candidate")" | tr '[:upper:]' '[:lower:]')"
      [[ "$cand_low" == "$ref_low" ]] || continue
      resolved="$(cd "$candidate" && pwd -P 2>/dev/null)" || continue
      case ":$seen:" in *":$resolved:"*) continue ;; esac
      seen+=":$resolved"
      matches+=("$resolved")
    done < <(find "$root" -maxdepth 8 \
      -type d \( -name node_modules -o -name .next -o -name .gradle \
        -o -name target -o -name build -o -name dist -o -name .cache \) -prune \
      -o -name .git \( -type d -o -type f \) -print -prune 2>/dev/null)
  done < <(new_project_roots)
  if ((${#matches[@]} == 0)); then
    while IFS= read -r root; do
      [[ -n "$root" && -d "$root" ]] || continue
      while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        cand_low="$(printf '%s' "$(basename "$candidate")" | tr '[:upper:]' '[:lower:]')"
        [[ "$cand_low" == "$ref_low" ]] || continue
        resolved="$(cd "$candidate" && pwd -P 2>/dev/null)" || continue
        case ":$seen:" in *":$resolved:"*) continue ;; esac
        seen+=":$resolved"
        matches+=("$resolved")
      done < <(find "$root" -mindepth 1 -maxdepth 3 -type d \
        \( -name node_modules -o -name .git -o -name .cache -o -name build -o -name dist \) -prune \
        -o -type d -print 2>/dev/null)
    done < <(new_project_roots)
  fi
  if [[ -n "$suffix_filter" ]]; then
    local suf_low
    suf_low="$(printf '%s' "$suffix_filter" | tr '[:upper:]' '[:lower:]')"
    for m in ${matches[@]+"${matches[@]}"}; do
      if [[ "$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]')" == *"$suf_low" ]]; then
        filtered+=("$m")
      fi
    done
    matches=(${filtered[@]+"${filtered[@]}"})
  fi
  case "${#matches[@]}" in
    0)
      reply "Project '$ref' not found."
      return 1
      ;;
    1)
      resolved_dir="${matches[0]}"
      return 0
      ;;
    *)
      local list_msg="Multiple projects match '$ref'. Pass folder/name:"$'\n'
      for m in "${matches[@]}"; do
        list_msg="$list_msg- ${m#"$HOME/"}"$'\n'
      done
      reply "$list_msg"
      return 1
      ;;
  esac
}

unique_tab_label() {
  local base="$1" cand="$1" n=2 low entry elow clash
  load_managers
  while :; do
    low="$(printf '%s' "$cand" | tr '[:upper:]' '[:lower:]')"
    clash=0
    for entry in ${managers[@]+"${managers[@]}"}; do
      elow="$(jf "$entry" .label | tr '[:upper:]' '[:lower:]')"
      if [[ "$elow" == "$low" ]]; then
        clash=1
        break
      fi
    done
    ((clash == 0)) && { printf '%s' "$cand"; return 0; }
    cand="${base}-${n}"
    n=$((n + 1))
  done
}

cmd_new() {
  local rest="$1" a1="" a2="" a3="" spec agent_name="squad-devkit" launcher="squad-devkit" rc=0
  local project_ref="" custom_name="" bin herdr_sock ws_json ws_id create_json pane_id tab_label dir_short
  # Parse up to 3 whitespace-separated args:
  #   /new                              -> squad-devkit in general workspace
  #   /new <agent> [project] [name]     -> agent in project (or general workspace if '-' / empty)
  #   /new <project> [name]             -> squad-devkit in project
  if [[ -n "$rest" ]]; then
    read -r a1 a2 a3 _ <<<"$rest"
  fi
  if [[ -n "$a1" ]]; then
    if spec="$(resolve_new_agent "$a1")"; then
      agent_name="${spec%%$'\t'*}"
      launcher="${spec#*$'\t'}"
      project_ref="$a2"
      custom_name="$a3"
    else
      rc=$?
      if ((rc == 2)); then
        reply "Could not prepare the guard settings; not starting claude."
        return 1
      fi
      project_ref="$a1"
      custom_name="$a2"
    fi
  fi
  if [[ -n "$custom_name" ]]; then
    if [[ ! "$custom_name" =~ ^[A-Za-z0-9._-]{1,32}$ || "$custom_name" =~ ^[0-9]+$ ]]; then
      reply "Tab name must be 1-32 chars (letters, digits, ., _, -; not all digits)."
      return 1
    fi
  fi
  bin="${launcher%% *}"
  if ! PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin" command -v "$bin" >/dev/null 2>&1; then
    reply "'$bin' is not installed on this machine."
    return 1
  fi
  herdr_sock="${HERDR_SOCKET:-${XDG_CONFIG_HOME:-$HOME/.config}/herdr/herdr.sock}"
  if ! command -v herdr >/dev/null 2>&1 || [[ ! -S "$herdr_sock" && "${SQUAD_TELEGRAM_HERDR_DISCOVER:-}" != force ]]; then
    reply "herdr is not running on this machine."
    return 1
  fi
  resolve_new_project "$project_ref" || return 1
  if tg_workspace_excluded "$resolved_dir"; then
    reply "That workspace is excluded from Telegram."
    return 1
  fi
  if [[ -n "$custom_name" ]]; then
    tab_label="$custom_name"
  elif [[ -n "$project_ref" && "$project_ref" != "-" && "$project_ref" != "." ]]; then
    tab_label="$(basename "$resolved_dir" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-*//;s/-*$//' | cut -c 1-28)"
    [[ -n "$tab_label" && ! "$tab_label" =~ ^[0-9]+$ ]] || tab_label="$agent_name"
    tab_label="$(unique_tab_label "$tab_label")"
  else
    tab_label="$(unique_tab_label "$agent_name")"
  fi
  ws_json="$(run_limited 2 herdr workspace list || true)"
  ws_id=""
  if [[ -n "$ws_json" ]]; then
    ws_id="$(printf '%s' "$ws_json" | squad_jq -r '[.result.workspaces[]? | select(.focused == true) | .workspace_id][0] // .result.workspaces[0].workspace_id // ""' 2>/dev/null || true)"
  fi
  [[ -n "$ws_id" ]] || ws_id="${HERDR_WORKSPACE_ID:-}"
  local create_args=(tab create --cwd "$resolved_dir" --label "$tab_label" --no-focus)
  [[ -z "$ws_id" ]] || create_args=(tab create --workspace "$ws_id" --cwd "$resolved_dir" --label "$tab_label" --no-focus)
  create_json="$(run_limited 3 herdr "${create_args[@]}" || true)"
  pane_id="$(printf '%s' "$create_json" | squad_jq -r '.result.root_pane.pane_id // .result.pane.pane_id // ""' 2>/dev/null || true)"
  if [[ -z "$pane_id" || ! "$pane_id" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    reply "Could not create a new herdr tab."
    return 1
  fi
  herdr pane rename "$pane_id" "$tab_label" >/dev/null 2>&1 || true
  alias_set "herdr:$pane_id" "$tab_label" || true
  [[ "${SQUAD_TELEGRAM_HERDR_DISCOVER:-}" == force ]] || sleep 0.3
  if ! herdr pane run "$pane_id" "$launcher" >/dev/null 2>&1; then
    reply "Opened tab $tab_label ($pane_id), but failed to launch $launcher."
    return 1
  fi
  printf '%s\n' "herdr:$pane_id" >"$state_dir/current"
  dir_short="${resolved_dir/#$HOME/\~}"
  log "new tab=$tab_label pane=$pane_id agent=$agent_name"
  send_msg "" "" "✓ Đã mở tab $tab_label [$agent_name] tại $dir_short
Target hiện tại đã chuyển sang $tab_label - bạn có thể nhắn trực tiếp ngay." "$tab_label" "opened:$tab_label" || true
}

ask_close_target() {
  local entry="$1" label kind key agent status pane_id
  label="$(jf "$entry" .label)"
  kind="$(jf "$entry" .pane.kind)"
  key="$(entry_key "$entry")"
  agent="$(jf "$entry" '.agent // ""')"
  status="$(jf "$entry" '.status // ""')"
  pane_id="$(jf "$entry" '.pane.id // ""')"
  if [[ "$kind" != herdr && "$kind" != tmux ]]; then
    reply "$label cannot be closed from Telegram (pane kind: $kind)."
    return 1
  fi
  local meta="$pane_id"
  [[ -z "$agent" ]] || meta="$agent · $status · $pane_id"
  send_msg "" "" "⚠️ Xác nhận đóng tab/pane $label [$meta]?" "$label" "confirm_close:$key" || true
}

execute_close_entry() {
  local entry="$1" label kind id socket key safe cur
  label="$(jf "$entry" .label)"
  kind="$(jf "$entry" .pane.kind)"
  id="$(jf "$entry" '.pane.id // ""')"
  socket="$(jf "$entry" '.pane.socket // ""')"
  key="$(entry_key "$entry")"
  case "$kind" in
    herdr)
      if [[ ! "$id" =~ ^[A-Za-z0-9._:-]+$ || "$id" == -* ]]; then
        reply "$label has an invalid pane."
        return 1
      fi
      herdr pane close "$id" >/dev/null 2>&1 || { reply "Could not close $label."; return 1; }
      safe="$(printf '%s' "$id" | tr -c 'A-Za-z0-9._-' '_')"
      rm -f "$state_dir/watch/$safe.watch" 2>/dev/null || true
      alias_set "herdr:$id" "" || true
      ;;
    tmux)
      if [[ ! "$id" =~ ^%[0-9]+$ ]]; then
        reply "$label has an invalid pane."
        return 1
      fi
      local tmux_args=()
      [[ -z "$socket" ]] || tmux_args=(-S "$socket")
      tmux ${tmux_args[@]+"${tmux_args[@]}"} kill-pane -t "$id" >/dev/null 2>&1 || { reply "Could not close $label."; return 1; }
      ;;
    *)
      reply "$label cannot be closed from Telegram."
      return 1
      ;;
  esac
  alias_set "$key" "" || true
  cur="$(cat "$state_dir/current" 2>/dev/null || true)"
  if [[ "$cur" == "$key" || ("$kind" == herdr && "$cur" == "herdr:$id") ]]; then
    rm -f "$state_dir/current" 2>/dev/null || true
  fi
  log "close kind=$kind label=$label"
  reply "✓ Đã đóng $label."
}

# ---------------------------------------------------------------- inbound

cmd_help() {
  reply "/list: show managers and live herdr agents (with tab names & context)
/<n|name> [text]: switch to a tab/number (or send text directly without /to)
/to <n|name> <text>: send text to a target by number or name
/new [agent] [project|-] [name]: open a new tab (default: squad-devkit; agents: squad, claude, agy, codex, opencode, grok)
/close <n|name>: close a tab/pane (asks confirmation first; add -f to skip)
/name <n|name> <new-name>: give a pane an easy short name (or '-' to clear)
/summary [n|name]: concise summary of the latest result on screen (default: current)
/read [n|name]: full recent screen output of a pane (default: current)
/plan [name]: list plan bundles, or show one bundle's status
/key [n|name] <Enter|Esc|C-c|Tab|Up|Down|Space>: send a control key
text: goes to the current target
reply to a bot message: goes to that message's target
/help: this list"
}

# handle_text TEXT REPLY_TO_ID REPLY_TO_IS_BOT
handle_text() {
  local raw="$1" reply_to="$2" reply_bot="$3" text cmd rest target label entry current candidate
  if (($(printf '%s' "$raw" | squad_jq -Rrs 'length') > 2000)); then
    reply "Message too long (max 2000 characters)."
    return
  fi
  text="$(tg_sanitize "$raw" 2000)"
  text="${text//$'\n'/ }"
  text="${text#"${text%%[![:space:]]*}"}"
  text="${text%"${text##*[![:space:]]}"}"
  [[ -n "$text" ]] || return 0
  if [[ "$text" == /* ]]; then
    cmd="${text%% *}"
    rest=""
    [[ "$text" == *" "* ]] && rest="${text#* }"
    cmd="${cmd%%@*}"
    case "$cmd" in
      /list) cmd_list ;;
      /plan)
        cmd_plan "${rest%% *}" ;;
      /help | /start) cmd_help ;;
      /new | /open)
        cmd_new "$rest" || true
        ;;
      /close)
        target="${rest%% *}"
        text=""
        [[ "$rest" == *" "* ]] && text="${rest#* }"
        text="${text#"${text%%[![:space:]]*}"}"
        if [[ -z "$target" ]]; then
          reply "Usage: /close <n|name>  (confirms before closing; add -f to skip)"
        elif resolve_target "$target"; then
          if [[ "$text" == "-f" || "$text" == "--force" ]]; then
            execute_close_entry "$found" || true
          else
            ask_close_target "$found" || true
          fi
        fi
        ;;
      /to)
        target="${rest%% *}"
        text=""
        [[ "$rest" == *" "* ]] && text="${rest#* }"
        text="${text#"${text%%[![:space:]]*}"}"
        if [[ -z "$target" || -z "$text" ]]; then
          reply "Usage: /to <n|name> <text>"
        elif resolve_target "$target"; then
          printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
          deliver "$found" "$text" || true
        fi
        ;;
      /name | /rename)
        target="${rest%% *}"
        text=""
        [[ "$rest" == *" "* ]] && text="${rest#* }"
        text="${text#"${text%%[![:space:]]*}"}"
        if [[ -z "$target" || -z "$text" ]]; then
          reply "Usage: /name <n|name> <new-name>  (use '-' to clear)"
        elif resolve_target "$target"; then
          local old_label new_name fkey fkind fid
          old_label="$(jf "$found" .label)"
          fkey="$(entry_key "$found")"
          fkind="$(jf "$found" .pane.kind)"
          fid="$(jf "$found" .pane.id)"
          new_name="${text%% *}"
          if [[ "$new_name" == "-" || "$new_name" == clear ]]; then
            alias_set "$fkey" ""
            [[ "$fkind" == herdr && -n "$fid" ]] && herdr pane rename "$fid" --clear >/dev/null 2>&1 || true
            reply "✓ Cleared custom name for $old_label"
          elif [[ ! "$new_name" =~ ^[A-Za-z0-9._-]{1,32}$ || "$new_name" =~ ^[0-9]+$ ]]; then
            reply "Name must be 1-32 chars (letters, digits, ., _, -; not all digits)."
          else
            alias_set "$fkey" "$new_name"
            [[ "$fkind" == herdr && -n "$fid" ]] && herdr pane rename "$fid" "$new_name" >/dev/null 2>&1 || true
            reply "✓ Renamed $old_label → $new_name (call with: /to $new_name <text>)" "$new_name"
          fi
        fi
        ;;
      /summary | /sum)
        target="${rest%% *}"
        if [[ -z "$target" ]]; then
          if resolve_current; then
            summarize_pane "$found" || true
          else
            reply "No manager selected. Send /list, then /summary <n>."
          fi
        elif resolve_target "$target"; then
          printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
          summarize_pane "$found" || true
        fi
        ;;
      /read | /screen)
        target="${rest%% *}"
        if [[ -z "$target" ]]; then
          if resolve_current; then
            read_pane "$found" || true
          else
            reply "No manager selected. Send /list, then /read <n>."
          fi
        elif resolve_target "$target"; then
          printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
          read_pane "$found" || true
        fi
        ;;
      /key)
        target="${rest%% *}"
        text=""
        [[ "$rest" == *" "* ]] && text="${rest#* }"
        text="${text#"${text%%[![:space:]]*}"}"
        if [[ -z "$target" ]]; then
          reply "Usage: /key [n|label] <Enter|Esc|C-c|Tab|Up|Down|Space>"
        elif [[ -z "$text" ]]; then
          if resolve_current; then
            send_control_key "$found" "$target" || true
          else
            reply "No manager selected. Send /list, then /key <n> <key>."
          fi
        elif resolve_target "$target"; then
          printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
          send_control_key "$found" "$text" || true
        fi
        ;;
      *)
        target="${cmd#/}"
        local sc_rc=0 sc_label
        resolve_target "$target" shortcut || sc_rc=$?
        if ((sc_rc == 0)); then
          sc_label="$(jf "$found" .label)"
          printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
          text="${rest#"${rest%%[![:space:]]*}"}"
          if [[ -n "$text" ]]; then
            deliver "$found" "$text" || true
          else
            reply "✓ Đã chuyển sang $sc_label - bạn có thể nhắn thẳng luôn." "$sc_label"
          fi
        elif ((sc_rc == 2)); then
          reply "Unknown command. Send /help."
        fi
        ;;
    esac
    return
  fi
  if [[ -n "$reply_to" ]]; then
    label="$(awk -F '\t' -v id="$reply_to" '$1 == id { l = $2 } END { print l }' "$state_dir/msgmap" 2>/dev/null || true)"
    if [[ -n "$label" ]]; then
      resolve_target "$label" exact && { deliver "$found" "$text" || true; }
      return
    elif [[ "$reply_bot" == true ]]; then
      reply "I don't know which manager that message came from. Use /to."
      return
    fi
  fi
  if ! resolve_current; then
    reply "No manager selected. Send /list, then /to <n> <text>."
    return
  fi
  deliver "$found" "$text" || true
}

# handle_callback CALLBACK_ID DATA: handle taps on inline quick-action buttons.
handle_callback() {
  local cb_id="$1" data="$2" rest action label
  if [[ -n "$cb_id" ]]; then
    tg_api answerCallbackQuery "$(squad_jq -nc --arg id "$cb_id" '{callback_query_id: $id}')" >/dev/null 2>&1 || true
  fi
  [[ "$data" == act:* ]] || return 0
  rest="${data#act:}"
  action="${rest%%:*}"
  label=""
  [[ "$rest" == *:* ]] && label="${rest#*:}"
  case "$action" in
    list)
      cmd_list
      ;;
    read)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
        read_pane "$found" || true
      }
      ;;
    summary)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
        summarize_pane "$found" || true
      }
      ;;
    esc)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
        send_control_key "$found" Esc || true
      }
      ;;
    continue)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
        deliver "$found" "tiếp tục" || true
      }
      ;;
    yes)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
        deliver "$found" "y" || true
      }
      ;;
    no)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        printf '%s\n' "$(entry_key "$found")" >"$state_dir/current"
        deliver "$found" "n" || true
      }
      ;;
    askclose)
      [[ -n "$label" ]] && resolve_target "$label" exact && {
        ask_close_target "$found" || true
      }
      ;;
    closeyes)
      if [[ -n "$label" ]] && resolve_by_key "$label"; then
        execute_close_entry "$found" || true
      else
        reply "That tab is already closed."
      fi
      ;;
    closeno)
      reply "Đã hủy đóng tab."
      ;;
  esac
}

# process_updates RESPONSE_JSON: only the paired private chat is served.
process_updates() {
  local response="$1" max update fields text reply_to reply_bot cb_id cb_data
  max="$(printf '%s' "$response" | squad_jq -r '[.result[]?.update_id] | max // empty')"
  [[ "$max" =~ ^[0-9]+$ ]] || return 0
  # Advance first: an update is handled at most once, even after a crash.
  if ! { printf '%s\n' "$((max + 1))" >"$state_dir/offset.tmp" && mv "$state_dir/offset.tmp" "$state_dir/offset"; } 2>/dev/null; then
    log "offset-write-failed"
    return 1
  fi
  while IFS= read -r update; do
    [[ -n "$update" ]] || continue
    if [[ "$(printf '%s' "$update" | squad_jq -r 'has("callback_query")')" == true ]]; then
      fields="$(printf '%s' "$update" | squad_jq -r --arg chat "$chat_id" '
        .callback_query
        | select((.from.id | tostring) == $chat
            and (.message.chat.id | tostring) == $chat
            and .message.chat.type == "private"
            and (.data | type) == "string")
        | [(.id // ""), .data] | @tsv')"
      if [[ -z "$fields" ]]; then
        log "dropped-callback"
        continue
      fi
      cb_id="${fields%%$'\t'*}"
      cb_data="${fields#*$'\t'}"
      handle_callback "$cb_id" "$cb_data"
      continue
    fi
    fields="$(printf '%s' "$update" | squad_jq -r --arg chat "$chat_id" '
      select((.message.chat.id | tostring) == $chat and .message.chat.type == "private"
        and (.message.from.id | tostring) == $chat and (.message.text | type) == "string")
      | .message | [(.reply_to_message.message_id // ""), (.reply_to_message.from.is_bot // false)] | @tsv')"
    if [[ -z "$fields" ]]; then
      log "dropped-update"
      continue
    fi
    reply_to="${fields%%$'\t'*}"
    reply_bot="${fields#*$'\t'}"
    text="$(printf '%s' "$update" | squad_jq -r '.message.text')"
    [[ "$reply_to" =~ ^[0-9]*$ ]] || reply_to=""
    handle_text "$text" "$reply_to" "$reply_bot"
  done < <(printf '%s' "$response" | squad_jq -c '.result[]?')
}

# ---------------------------------------------------------------- outbound

flush_outbox() {
  local dir="$state_dir/outbox" file label kind text pane_id prefix tries n sent=0 loaded=0
  local display_header map_label actions_spec entry epane elabel eorig esource eagent etitle ews ehint
  [[ -d "$dir" ]] || return 0
  for file in "$dir"/*.json; do
    [[ -f "$file" ]] || continue
    ((sent < 20)) || break
    if ! label="$(squad_jq -er '.label | strings' "$file" 2>/dev/null)" ||
      ! kind="$(squad_jq -er '.kind | strings' "$file" 2>/dev/null)" ||
      ! text="$(squad_jq -er '.text | strings' "$file" 2>/dev/null)"; then
      log "outbox-bad-file"
      rm -f "$file"
      continue
    fi
    pane_id="$(squad_jq -r '.pane_id // ""' "$file" 2>/dev/null || true)"
    if ! tg_push_content; then
      # Metadata only: a turn finished, a worker alerted; the text stays on the laptop.
      case "$kind" in
        reply) text="Finished a turn. Tap Summary or /read to view." ;;
        worker) text="$(printf '%s' "$text" | squad_jq -Rrs 'split("\n")[0][0:200]' 2>/dev/null || true)" ;;
      esac
    fi
    display_header="$label"
    map_label="$label"
    actions_spec=""
    if [[ -n "$pane_id" || "$kind" == worker ]]; then
      if ((loaded == 0)); then
        load_managers
        loaded=1
      fi
      for entry in ${managers[@]+"${managers[@]}"}; do
        epane="$(jf "$entry" '.pane.id // ""')"
        elabel="$(jf "$entry" '.label // ""')"
        eorig="$(jf "$entry" '.orig_label // ""')"
        if [[ (-n "$pane_id" && "$epane" == "$pane_id") || "$elabel" == "$label" || (-n "$eorig" && "$eorig" == "$label") ]]; then
          map_label="$elabel"
          display_header="$elabel"
          esource="$(jf "$entry" '.source // ""')"
          if [[ "$esource" == herdr-auto ]]; then
            eagent="$(jf "$entry" '.agent // "agent"')"
            etitle="$(jf "$entry" '.title // ""' | tr -d '\000-\037\177')"
            ews="$(jf "$entry" '.workspace // ""')"
            ehint=""
            if tg_push_content; then
              ehint="$(herdr_context_hint "$epane" "$eagent" "$etitle" "$ews")"
            fi
            [[ -z "$ehint" ]] || display_header="$elabel · $ehint"
          fi
          break
        fi
      done
    fi
    case "$kind" in
      reply) prefix=""; actions_spec="reply:$map_label" ;;
      waiting) prefix="⏳ waiting:"; actions_spec="waiting:$map_label" ;;
      worker)
        prefix="🔧"
        [[ "$display_header" == "$label" && -z "$pane_id" ]] || actions_spec="worker:$map_label"
        ;;
      *) rm -f "$file"; continue ;;
    esac
    if send_msg "$display_header" "$prefix" "$text" "$map_label" "$actions_spec"; then
      rm -f "$file" "$dir/.tries-${file##*/}.n"
      sent=$((sent + 1))
      log "sent kind=$kind label=$label"
    else
      log "send-failed kind=$kind label=$label http=$TG_CODE"
      tries="$dir/.tries-${file##*/}.n"
      if [[ "$TG_CODE" =~ ^4[0-9][0-9]$ && "$TG_CODE" != 429 ]]; then
        # Telegram will never accept this message: drop it, do not block the queue.
        log "dropped-rejected kind=$kind label=$label"
        rm -f "$file" "$tries"
        continue
      fi
      if ((TG_SENT > 0)); then
        # Some chunks went out; a retry repeats them, so give up after 3 tries.
        n="$(cat "$tries" 2>/dev/null || true)"
        [[ "$n" =~ ^[0-9]+$ ]] || n=0
        n=$((n + 1))
        if ((n >= 3)); then
          log "dropped-partial kind=$kind label=$label"
          rm -f "$file" "$tries"
          continue
        fi
        printf '%s\n' "$n" >"$tries"
      fi
      return 1
    fi
  done
  return 0
}

# ---------------------------------------------------------------- run

load_credentials() {
  token="$(cfg_get TELEGRAM_BOT_TOKEN)"
  chat_id="$(cfg_get TELEGRAM_CHAT_ID)"
  [[ "$token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ && "$chat_id" =~ ^-?[0-9]+$ ]]
}

poll_once() {
  local offset=0 body wait_s=25 f
  # Queued messages or watched herdr panes: poll briefly so replies go out within seconds.
  for f in "$state_dir"/outbox/*.json; do
    [[ -f "$f" ]] && { wait_s=1; break; }
  done
  if [[ "$wait_s" != 1 ]]; then
    for f in "$state_dir"/watch/*.watch; do
      [[ -f "$f" ]] && { wait_s=2; break; }
    done
  fi
  [[ ! -f "$state_dir/offset" ]] || offset="$(cat "$state_dir/offset" 2>/dev/null || echo 0)"
  [[ "$offset" =~ ^[0-9]+$ ]] || offset=0
  body="$(squad_jq -nc --argjson offset "$offset" --argjson timeout "$wait_s" '{offset: $offset, timeout: $timeout, allowed_updates: ["message", "callback_query"]}')"
  tg_api getUpdates "$body" || return 1
  process_updates "$TG_RESP"
}

daemon_alive() {
  local pid
  pid="$(cat "$pid_file" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null &&
    [[ "$(ps -p "$pid" -o command= 2>/dev/null)" == *"squad-telegram.sh run"* ]]
}

cleanup_pid() {
  [[ "$(cat "$pid_file" 2>/dev/null)" != "$$" ]] || rm -f "$pid_file"
  ((lock_held == 0)) || rmdir "$state_dir/daemon.lock" 2>/dev/null || true
}

# take_lock: mkdir is atomic, so two daemons can never both pass. A lock whose
# owner is gone is stale; wait briefly first, as the owner may be mid-start.
take_lock() {
  local i
  for ((i = 0; i < 12; i++)); do
    if mkdir "$state_dir/daemon.lock" 2>/dev/null; then
      lock_held=1
      return 0
    fi
    daemon_alive && return 1
    sleep 0.1
  done
  rmdir "$state_dir/daemon.lock" 2>/dev/null || true
  if mkdir "$state_dir/daemon.lock" 2>/dev/null; then
    lock_held=1
    return 0
  fi
  return 1
}

cmd_run() {
  ensure_state_dir
  if ! load_credentials; then
    echo "Not paired. Run: squad-devkit telegram setup" >&2
    exit 1
  fi
  if [[ "${SQUAD_TELEGRAM_ONCE:-}" != 1 ]]; then
    trap cleanup_pid EXIT
    if ! take_lock; then
      echo "Already running (pid $(cat "$pid_file" 2>/dev/null || echo '?'))"
      exit 0
    fi
    (umask 077 && printf '%s\n' "$$" >"$pid_file")
  fi
  (umask 077 && touch "$log_file")
  log "daemon-start"
  local backoff=0
  while true; do
    if poll_once; then
      backoff=0
    else
      log "poll-failed"
      if [[ "${SQUAD_TELEGRAM_ONCE:-}" != 1 ]]; then
        if ((backoff == 0)); then backoff=5; else backoff=30; fi
        sleep "$backoff"
      fi
    fi
    flush_outbox || true
    check_herdr_watches || true
    [[ "${SQUAD_TELEGRAM_ONCE:-}" != 1 ]] || break
  done
}

cmd_start() {
  ensure_state_dir
  if daemon_alive; then
    echo "Already running (pid $(cat "$pid_file"))"
    return 0
  fi
  (umask 077 && touch "$log_file")
  (trap '' HUP; exec bash "$self" run >>"$log_file" 2>&1 </dev/null) &
  disown 2>/dev/null || true
  local i
  for ((i = 0; i < 30; i++)); do
    if daemon_alive; then
      echo "Started (pid $(cat "$pid_file"))"
      return 0
    fi
    sleep 0.1
  done
  echo "Could not start; see $log_file" >&2
  return 1
}

cmd_stop() {
  local pid i
  if ! daemon_alive; then
    rm -f "$pid_file"
    rmdir "$state_dir/daemon.lock" 2>/dev/null || true
    echo "Not running"
    return 0
  fi
  pid="$(cat "$pid_file")"
  kill "$pid" 2>/dev/null || true
  for ((i = 0; i < 50; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
  rm -f "$pid_file"
  rmdir "$state_dir/daemon.lock" 2>/dev/null || true
  echo "Stopped"
}

cmd_status() {
  local entry source agent status title
  if daemon_alive; then echo "daemon: running (pid $(cat "$pid_file"))"; else echo "daemon: stopped"; fi
  if tg_configured; then echo "paired: yes"; else echo "paired: no"; fi
  echo "managers:"
  load_managers
  for entry in ${managers[@]+"${managers[@]}"}; do
    source="$(jf "$entry" '.source // ""')"
    if [[ "$source" == herdr-auto ]]; then
      agent="$(jf "$entry" '.agent // "agent"')"
      status="$(jf "$entry" '.status // "unknown"')"
      title="$(jf "$entry" '.title // ""' | tr -d '\000-\037\177')"
      local hint
      hint="$(herdr_context_hint "$(jf "$entry" '.pane.id // ""')" "$agent" "$title" "$(jf "$entry" '.workspace // ""')")"
      if [[ -n "$hint" ]]; then
        printf '  %s [%s · %s] %s\n' "$(jf "$entry" .label)" "$agent" "$status" "$hint"
      else
        printf '  %s [%s · %s]\n' "$(jf "$entry" .label)" "$agent" "$status"
      fi
    else
      printf '  %s\n' "$(jf "$entry" .label)"
    fi
  done
  return 0
}

# ---------------------------------------------------------------- setup

cmd_setup() {
  local code timeout deadline now wait_s body response update_id fields paired_chat="" wrong=0 name existing_exclude
  ensure_state_dir
  if daemon_alive; then
    echo "The daemon is running: stop the daemon first (squad-devkit telegram stop)." >&2
    return 1
  fi
  if [[ "${SQUAD_TELEGRAM_TOKEN_STDIN:-}" == 1 ]]; then
    IFS= read -r token || true
  else
    printf 'Bot token from BotFather (input is hidden): '
    IFS= read -rs token || true
    printf '\n'
  fi
  if [[ ! "$token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
    echo "That does not look like a bot token." >&2
    return 1
  fi
  if ! tg_api getMe; then
    echo "Telegram rejected the token (or the network is down)." >&2
    return 1
  fi
  name="$(printf '%s' "$TG_RESP" | squad_jq -r '.result.username // empty')"
  # SQUAD_TELEGRAM_TEST_CODE is test-only: it fixes the pairing code, and is
  # ignored unless SQUAD_TELEGRAM_TESTING=1 is set too.
  code=""
  [[ "${SQUAD_TELEGRAM_TESTING:-}" != 1 ]] || code="${SQUAD_TELEGRAM_TEST_CODE:-}"
  [[ "$code" =~ ^[0-9]{6}$ ]] || code="$(printf '%06d' $(($(od -An -N4 -tu4 /dev/urandom | tr -d ' ') % 1000000)))"
  echo "Bot ${name:+@$name }accepted."
  echo "Pairing code: $code"
  echo "Open a private chat with the bot in Telegram and send exactly this code."
  timeout="${SQUAD_TELEGRAM_PAIR_TIMEOUT:-300}"
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
  deadline=$(($(date +%s) + timeout))
  offset=0
  # Skip what was queued before setup began: offset -1 returns only the newest
  # update and confirms the older ones, so an old message cannot pair.
  if ! tg_api getUpdates '{"offset":-1,"timeout":0,"allowed_updates":["message"]}'; then
    echo "Could not reach Telegram." >&2
    return 1
  fi
  update_id="$(printf '%s' "$TG_RESP" | squad_jq -r '[.result[]?.update_id] | max // empty')"
  [[ ! "$update_id" =~ ^[0-9]+$ ]] || offset=$((update_id + 1))
  while true; do
    now="$(date +%s)"
    ((now < deadline)) || break
    wait_s=$((deadline - now))
    ((wait_s <= 25)) || wait_s=25
    body="$(squad_jq -nc --argjson offset "$offset" --argjson timeout "$wait_s" '{offset: $offset, timeout: $timeout, allowed_updates: ["message"]}')"
    if ! tg_api getUpdates "$body"; then
      sleep 2
      continue
    fi
    response="$TG_RESP"
    while IFS= read -r update; do
      [[ -n "$update" ]] || continue
      update_id="$(printf '%s' "$update" | squad_jq -r '.update_id')"
      [[ "$update_id" =~ ^[0-9]+$ ]] && offset=$((update_id + 1))
      # Private chats only; the text must be exactly the code.
      fields="$(printf '%s' "$update" | squad_jq -r '
        select(.message.chat.type == "private" and (.message.from.id | tostring) == (.message.chat.id | tostring)
          and (.message.text | type) == "string") | [(.message.chat.id | tostring), .message.text] | @tsv')"
      [[ -n "$fields" ]] || continue
      if [[ "${fields#*$'\t'}" == "$code" && "${fields%%$'\t'*}" =~ ^[0-9]+$ ]]; then
        paired_chat="${fields%%$'\t'*}"
        break
      fi
      wrong=$((wrong + 1))
      if ((wrong > 10)); then
        echo "Too many wrong codes; pairing stopped. Run setup again." >&2
        return 1
      fi
    done < <(printf '%s' "$response" | squad_jq -c '.result[]?')
    [[ -z "$paired_chat" ]] || break
  done
  if [[ -z "$paired_chat" ]]; then
    echo "Timed out: nothing saved." >&2
    return 1
  fi
  existing_exclude="$(cfg_get TELEGRAM_EXCLUDE)"
  mkdir -p "$(dirname "$config_file")"
  chmod 700 "$(dirname "$config_file")" 2>/dev/null || true
  (
    umask 077
    {
      printf 'TELEGRAM_BOT_TOKEN=%s\n' "$token"
      printf 'TELEGRAM_CHAT_ID=%s\n' "$paired_chat"
      [[ -z "$existing_exclude" ]] || printf 'TELEGRAM_EXCLUDE=%s\n' "$existing_exclude"
    } >"$config_file.tmp"
    mv "$config_file.tmp" "$config_file"
  )
  chmod 600 "$config_file"
  printf '%s\n' "$offset" >"$state_dir/offset"
  chat_id="$paired_chat"
  send_msg "" "" "Paired" >/dev/null 2>&1 || true
  echo "Paired. Next: squad-devkit telegram start"
}

case "${1:-}" in
  setup) cmd_setup ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  run) cmd_run ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 2 ;;
esac
