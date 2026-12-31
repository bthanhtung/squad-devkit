#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID ORCA_PANE_KEY SQUAD_DEVKIT_ORCA_TERMINAL
export SQUAD_DEVKIT_NOTIFY=0
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

# bash 3.2 (macOS) does not exit on a failed [[ ]] under set -e.
fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d "${TMPDIR:-/tmp}/telegram-daemon.XXXXXX")" || exit 1
temp_directory="$(cd "$temp_directory" && pwd -P)"
cleanup() {
  local pid
  for pid in ${keep_pids[@]+"${keep_pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  [[ -z "${daemon_script:-}" ]] || PATH="$bin:$PATH" bash "$daemon_script" stop >/dev/null 2>&1 || true
  rm -rf "$temp_directory"
}
keep_pids=()
trap cleanup EXIT

# A copy of the devkit scripts the daemon needs, with a fake squad-worker.
devkit="$temp_directory/devkit"
mkdir -p "$devkit/scripts/lib"
cp "$repo_root/scripts/squad-telegram.sh" "$devkit/scripts/"
cp "$repo_root/scripts/lib/squad-telegram-spool.sh" "$repo_root/scripts/lib/squad-jq.sh" "$devkit/scripts/lib/"
daemon_script="$devkit/scripts/squad-telegram.sh"
cat >"$devkit/scripts/squad-worker.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --list ]] || exit 2
for n in 0 1 2 3 4 5 6 7; do printf '%-12s %-7s %-10s pid %-7s %s\n' "worker-$n" omp dev "10$n" "Task $n"; done
EOF
chmod +x "$devkit/scripts/squad-worker.sh"

export HOME="$temp_directory/home"
export SQUAD_DEVKIT_TELEGRAM_CONFIG="$temp_directory/config/telegram.env"
export SQUAD_DEVKIT_TELEGRAM_STATE="$temp_directory/state/telegram"
export FAKE_DIR="$temp_directory/fake"
mkdir -p "$HOME" "$temp_directory/config" "$FAKE_DIR/updates" "$temp_directory/bin"
unset HERDR_PANE_ID TMUX_PANE TMUX SQUAD_DEVKIT_TELEGRAM SQUAD_DEVKIT_WORKSPACE || true
bin="$temp_directory/bin"
state="$SQUAD_DEVKIT_TELEGRAM_STATE"
token="123:FAKE"
calls="$FAKE_DIR/calls.log"
inject="$FAKE_DIR/inject.log"

# --- fakes -----------------------------------------------------------------
cat >"$bin/curl" <<'EOF'
#!/usr/bin/env bash
# Fake curl: reads the -K config from stdin, records method and body.
printf '%s\n' "$*" >>"$FAKE_DIR/argv.log"
cfg="$(cat)"
url="$(printf '%s\n' "$cfg" | sed -n 's/^url = "\(.*\)"$/\1/p')"
method="${url##*/}"
case "$url" in */bot123:FAKE/*) ;; *) echo "bad url" >>"$FAKE_DIR/badurl.log" ;; esac
body="$(printf '%s\n' "$cfg" | sed -n 's/^data-binary = "\(.*\)"$/\1/p' | sed -E 's/\\(["\\])/\1/g')"
jq -nc --arg m "$method" --arg b "$body" '{method: $m, body: ($b | fromjson? // $b)}' >>"$FAKE_DIR/calls.log"
[[ ! -e "$FAKE_DIR/netdown" ]] || exit 6
case "$method" in
  getMe) printf '{"ok":true,"result":{"username":"fakebot"}}\n200' ;;
  getUpdates)
    if [[ "$(printf '%s' "$body" | jq -r '.offset')" == -1 ]]; then
      if [[ -f "$FAKE_DIR/backlog.json" ]]; then cat "$FAKE_DIR/backlog.json"; else printf '{"ok":true,"result":[]}'; fi
      printf '\n200'
      exit 0
    fi
    sleep 0.2
    n=$(($(cat "$FAKE_DIR/counter" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$FAKE_DIR/counter"
    if [[ -f "$FAKE_DIR/updates/$n.json" ]]; then cat "$FAKE_DIR/updates/$n.json"; else printf '{"ok":true,"result":[]}'; fi
    printf '\n200'
    ;;
  sendMessage)
    if [[ -e "$FAKE_DIR/fail_send" ]]; then printf '{"ok":false}\n%s' "$(cat "$FAKE_DIR/fail_send" | grep . || echo 500)"; exit 0; fi
    if [[ -f "$FAKE_DIR/fail_match" ]] && printf '%s' "$body" | grep -qF "$(cat "$FAKE_DIR/fail_match")"; then printf '{"ok":false}\n400'; exit 0; fi
    if [[ -f "$FAKE_DIR/send_budget" ]]; then
      left="$(cat "$FAKE_DIR/send_budget")"
      if ((left <= 0)); then printf '{"ok":false}\n500'; exit 0; fi
      echo $((left - 1)) >"$FAKE_DIR/send_budget"
    fi
    n=$(($(cat "$FAKE_DIR/msgid" 2>/dev/null || echo 1000) + 1))
    echo "$n" >"$FAKE_DIR/msgid"
    printf '{"ok":true,"result":{"message_id":%s}}\n200' "$n"
    ;;
  answerCallbackQuery)
    printf '{"ok":true,"result":true}\n200'
    ;;
  *) printf '{"ok":false}\n404' ;;
esac
EOF
for tool in herdr tmux; do
  cat >"$bin/$tool" <<EOF
#!/usr/bin/env bash
printf '$tool' >>"\$FAKE_DIR/inject.log"
printf ' <%s>' "\$@" >>"\$FAKE_DIR/inject.log"
echo >>"\$FAKE_DIR/inject.log"
EOF
done
# Every pid looks like a manager, except the daemon (named in its pid file) and
# pids listed in not_manager.
cat >"$bin/ps" <<'EOF'
#!/usr/bin/env bash
pid=""
while [[ $# -gt 0 ]]; do [[ "$1" == -p ]] && pid="$2"; shift; done
if [[ "$pid" == "$(cat "$SQUAD_DEVKIT_TELEGRAM_STATE/daemon.pid" 2>/dev/null)" ]]; then
  echo "bash /x/squad-telegram.sh run"
elif grep -qx "$pid" "$FAKE_DIR/not_manager" 2>/dev/null; then echo "vim notes.txt"; else echo "bash /x/squad-devkit-manager.sh claude"; fi
EOF
chmod +x "$bin/curl" "$bin/herdr" "$bin/tmux" "$bin/ps"

# Fake manager process so the real ps shows a squad-devkit-manager command.
cat >"$bin/squad-devkit-manager" <<'EOF'
#!/usr/bin/env bash
sleep 300
EOF
chmod +x "$bin/squad-devkit-manager"

export PATH="$bin:$PATH"

# --- helpers ---------------------------------------------------------------
upd() { # id chat type text [reply_to_id reply_to_is_bot]
  jq -nc --argjson id "$1" --argjson chat "$2" --arg type "$3" --arg text "$4" \
    --argjson rid "${5:-0}" --argjson rbot "${6:-false}" \
    '{update_id: $id, message: ({message_id: ($id + 5000), from: {id: $chat, is_bot: false},
      chat: {id: $chat, type: $type}, text: $text}
      + (if $rid > 0 then {reply_to_message: {message_id: $rid, from: {id: 1, is_bot: $rbot}}} else {} end))}'
}
fixture() { # update objects for the next getUpdates call
  local n=$(($(find "$FAKE_DIR/updates" -name '*.json' | wc -l) + 1))
  printf '%s\n' "$@" | jq -sc '{ok: true, result: .}' >"$FAKE_DIR/updates/$n.json"
}
reset_fake() {
  rm -rf "$FAKE_DIR/updates" "$FAKE_DIR/counter" "$FAKE_DIR/backlog.json" "$FAKE_DIR/send_budget" "$FAKE_DIR/fail_match" "$FAKE_DIR/fail_send" "$FAKE_DIR/netdown" "$calls" "$inject"
  mkdir -p "$FAKE_DIR/updates"
  : >"$calls"
  : >"$inject"
}
run_once() { SQUAD_TELEGRAM_ONCE=1 bash "$daemon_script" run; }
sent_texts() { jq -r 'select(.method == "sendMessage") | .body.text' "$calls"; }
sent_count() { jq -r 'select(.method == "sendMessage") | 1' "$calls" | grep -c . || true; }
argv_line() { local out="$1" a; shift; for a in "$@"; do out="$out <$a>"; done; printf '%s\n' "$out"; }
file_mode() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }
num_of() { awk -F '\t' -v l="$1" '$2 == l { print NR }' "$state/lastlist"; }
write_config() { printf '%s\n' "$@" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"; }

# shellcheck source=../scripts/lib/squad-telegram-spool.sh
source "$repo_root/scripts/lib/squad-telegram-spool.sh"
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"

# --- managers: two workspaces on herdr and tmux, one without a pane, one dead
ws_a="$temp_directory/ws/projA"
ws_b="$temp_directory/ws/projB"
ws_c="$temp_directory/ws/projC"
mkdir -p "$ws_a" "$ws_b" "$ws_c"
squad-devkit-manager & pid_a=$!
squad-devkit-manager & pid_b=$!
squad-devkit-manager & pid_c=$!
squad-devkit-manager & pid_d=$!
keep_pids=("$pid_a" "$pid_b" "$pid_c" "$pid_d")
HERDR_PANE_ID=p_1 tg_registry_write projA/manager-1 manager-1 "$ws_a" "$pid_a" claude
TMUX_PANE=%5 TMUX=/tmp/tmux-501/default,1,0 tg_registry_write projB/manager-1 manager-1 "$ws_b" "$pid_b" claude
tg_registry_write projC/manager-1 manager-1 "$ws_c" "$pid_c" claude
tg_registry_write projD/manager-1 manager-1 "$temp_directory/ws/projD" "$pid_d" claude
kill "$pid_d"
wait "$pid_d" 2>/dev/null || true

# 1. Wrong chat, wrong chat type, wrong sender: no reply, no injection.
reset_fake
fixture "$(upd 10 99 private "/list")" "$(upd 11 42 group "hello")" "$(upd 12 99 supergroup "/to 1 hi")" \
  "$(upd 13 42 private "x" | jq -c '.message.from.id = 99')"
run_once
[[ "$(sent_count)" == 0 ]] || fail
[[ ! -s "$inject" ]] || fail
[[ "$(cat "$state/offset")" == 14 ]] || fail
[[ "$(file_mode "$state")" == 700 && "$(file_mode "$state/daemon.log")" == 600 ]] || fail

# 2. /list: live managers only, pane kinds, first 5 worker lines, right chat.
reset_fake
fixture "$(upd 20 42 private "/list")"
run_once
[[ "$(sent_count)" == 1 ]] || fail
[[ "$(jq -r 'select(.method == "sendMessage") | .body.chat_id' "$calls")" == 42 ]] || fail
list="$(sent_texts)"
n_a="$(num_of projA/manager-1)"
n_b="$(num_of projB/manager-1)"
n_c="$(num_of projC/manager-1)"
[[ -n "$n_a" && -n "$n_b" && -n "$n_c" ]] || fail
[[ "$(printf '%s\n' "$list" | sed -n 1p)" == "<b>📋 3 manager</b>" ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"⚫ $n_a. <b>manager-1</b> · projA"* ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"⚫ $n_b. <b>manager-1</b> · tmux · projB"* ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"⚫ $n_c. <b>manager-1</b> · not reachable · projC"* ]] || { echo "$list" >&2; fail; }
[[ "$list" != *projD* ]] || fail
[[ "$list" == *"<b>⚙️ Worker đang chạy (5)</b>"* && "$list" == *"• worker-4 · omp · dev — Task 4"* && "$list" != *"worker-5"* ]] || { echo "$list" >&2; fail; }
[[ "$(jq -r 'select(.method == "sendMessage") | .body.parse_mode' "$calls")" == HTML ]] || fail
[[ ! -e "$HOME/.config" ]] || true

# 2b. /list: one worker/worktree block per workspace, once even with two managers.
ws_dup="$temp_directory/ws/wsdup"
ws_none="$temp_directory/ws/wsnone"
mkdir -p "$ws_dup" "$ws_none"
sleep 300 & pid_e=$!
sleep 300 & pid_f=$!
sleep 300 & pid_g=$!
keep_pids+=("$pid_e" "$pid_f" "$pid_g")
tg_registry_write dup/manager-1 manager-1 "$ws_dup" "$pid_e" claude
tg_registry_write dup/manager-2 manager-2 "$ws_dup" "$pid_f" claude
tg_registry_write none/manager-1 manager-1 "$ws_none" "$pid_g" claude
cat >"$devkit/scripts/squad-worker.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --list ]] || exit 2
echo "list $PWD" >>"$FAKE_DIR/list_calls.log"
case "$(basename "$PWD")" in
  wsdup)
    printf '%-12s %-7s %-10s pid %-7s %s\n' worker-dup omp researcher 4321 Goal
    echo "Unmerged worktrees (squad-worker --merge <id> or --discard <id>):"
    echo "  t-deck  /tmp/wt/t-deck"
    echo "  be-envver  /tmp/wt/be-envver"
    ;;
  wsnone) echo "No running workers." ;;
esac
EOF
chmod +x "$devkit/scripts/squad-worker.sh"
reset_fake
rm -f "$FAKE_DIR/list_calls.log"
fixture "$(upd 21 42 private "/list")"
run_once
list="$(sent_texts)"
[[ "$list" == *"dup/manager-1"* && "$list" == *"dup/manager-2"* ]] || { echo "$list" >&2; fail; }
[[ "$(printf '%s\n' "$list" | grep -c '^• worker-dup · omp · researcher$')" == 1 ]] || { echo "$list" >&2; fail; }
[[ "$list" != *"Goal"* ]] || { echo "$list" >&2; fail; }
[[ "$(printf '%s\n' "$list" | grep -c '<b>🧩 Chưa merge:</b> t-deck, be-envver')" == 1 ]] || { echo "$list" >&2; fail; }
[[ "$(printf '%s\n' "$list" | grep -c "<b>⚙️ Worker đang chạy (1)</b> · $ws_dup")" == 1 ]] || { echo "$list" >&2; fail; }
[[ "$list" != *"/tmp/wt/"* && "$list" != *"$ws_none"* && "$list" != *"No running workers."* ]] || { echo "$list" >&2; fail; }
[[ "$(grep -c "list $ws_dup\$" "$FAKE_DIR/list_calls.log")" == 1 ]] || { cat "$FAKE_DIR/list_calls.log" >&2; fail; }
cat >"$devkit/scripts/squad-worker.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --list ]] || exit 2
for n in 1 2 3 4 5 6 7; do printf '%-12s %-7s %-10s pid %-7s %s\n' "worker-$n" omp dev "10$n" "Task $n"; done
EOF
chmod +x "$devkit/scripts/squad-worker.sh"

# 2c. /list: registered herdr managers show pane tab label + title; pane/tab list
# run once; a slow squad-worker --list (6s) still yields the workspace block.
ws_herdr="$temp_directory/ws/wsherdr"
mkdir -p "$ws_herdr"
sleep 300 & pid_h=$!
keep_pids+=("$pid_h")
HERDR_PANE_ID=w1:pTD tg_registry_write herdrpane/manager-1 manager-1 "$ws_herdr" "$pid_h" claude
sleep 300 & pid_i=$!
sleep 300 & pid_j=$!
sleep 300 & pid_k=$!
keep_pids+=("$pid_i" "$pid_j" "$pid_k")
HERDR_PANE_ID=w1:pCC tg_registry_write herdrcc/manager-1 manager-1 "$ws_herdr" "$pid_i" claude
HERDR_PANE_ID=w1:pDONE tg_registry_write herdrdone/manager-1 manager-1 "$ws_herdr" "$pid_j" claude
HERDR_PANE_ID=w1:pMISS tg_registry_write herdrmiss/manager-1 manager-1 "$ws_herdr" "$pid_k" claude
cat >"$bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf 'herdr' >>"$FAKE_DIR/herdr_list.log"
printf ' <%s>' "$@" >>"$FAKE_DIR/herdr_list.log"
echo >>"$FAKE_DIR/herdr_list.log"
case "$1 $2" in
  "pane list") cat <<'JSON'
{"result":{"panes":[{"pane_id":"w1:pTD","tab_id":"w1:t2G","label":"","terminal_title_stripped":"Trạng thái 4 IP phía TNEX","agent_status":"idle"},
{"pane_id":"p_1","tab_id":"w1:t3H","label":"","terminal_title_stripped":"Pane title","agent_status":"working"},
{"pane_id":"w1:pCC","tab_id":"w1:tCC","label":"","terminal_title_stripped":"Claude Code","agent_status":"blocked"},
{"pane_id":"w1:pDONE","tab_id":"w1:tDONE","label":"","terminal_title_stripped":"Finished task","agent_status":"done"}]}}
JSON
    ;;
  "tab list") cat <<'JSON'
{"result":{"tabs":[{"tab_id":"w1:t2G","label":"FLG-4994","number":80},{"tab_id":"w1:t3H","label":"42","number":81},
{"tab_id":"w1:tCC","label":"My & Tab","number":82},{"tab_id":"w1:tDONE","label":"DoneTab","number":83}]}}
JSON
    ;;
  *) echo '{"result":{}}' ;;
esac
EOF
chmod +x "$bin/herdr"
cat >"$devkit/scripts/squad-worker.sh" <<EOF
#!/usr/bin/env bash
[[ "\${1:-}" == --list ]] || exit 2
if [[ "\$PWD" == "$ws_herdr" ]]; then sleep 6; printf '%-12s %-7s %-10s pid %-7s %s\n' worker-slow omp dev 777 "Slow task"; else echo "No running workers."; fi
EOF
chmod +x "$devkit/scripts/squad-worker.sh"
reset_fake
rm -f "$FAKE_DIR/herdr_list.log"
fixture "$(upd 22 42 private "/list")"
run_once
list="$(sent_texts)"
n_td="$(num_of herdrpane/manager-1)"
n_cc="$(num_of herdrcc/manager-1)"
n_done="$(num_of herdrdone/manager-1)"
n_miss="$(num_of herdrmiss/manager-1)"
[[ -n "$n_td" && -n "$n_cc" && -n "$n_done" && -n "$n_miss" ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"⚪ $n_td. <b>FLG-4994</b> — Trạng thái 4 IP phía TNEX · wsherdr"* ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"🟢 $n_a. <b>manager-1</b> — Pane title · projA"* && "$list" != *"· 42"* ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"🟡 $n_cc. <b>My &amp; Tab</b> · wsherdr"* && "$list" != *"My & Tab"* ]] || { echo "$list" >&2; fail; }
[[ "$list" != *"Claude Code"* ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"⚪ $n_done. <b>DoneTab</b> — Finished task · wsherdr"* ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"⚫ $n_miss. <b>herdrmiss/manager-1</b> · wsherdr"* ]] || { echo "$list" >&2; fail; }
[[ "$(printf '%s\n' "$list" | grep -c "<b>⚙️ Worker đang chạy (1)</b> · $ws_herdr")" == 1 ]] || { echo "$list" >&2; fail; }
[[ "$list" == *"• worker-slow · omp · dev — Slow task"* ]] || { echo "$list" >&2; fail; }
[[ "$(jq -r 'select(.method == "sendMessage") | .body.parse_mode' "$calls")" == HTML ]] || fail
[[ "$(grep -cF 'herdr <pane> <list>' "$FAKE_DIR/herdr_list.log")" == 1 ]] || { cat "$FAKE_DIR/herdr_list.log" >&2; fail; }
[[ "$(grep -cF 'herdr <tab> <list>' "$FAKE_DIR/herdr_list.log")" == 1 ]] || { cat "$FAKE_DIR/herdr_list.log" >&2; fail; }
cat >"$bin/herdr" <<EOF
#!/usr/bin/env bash
printf 'herdr' >>"\$FAKE_DIR/inject.log"
printf ' <%s>' "\$@" >>"\$FAKE_DIR/inject.log"
echo >>"\$FAKE_DIR/inject.log"
EOF
chmod +x "$bin/herdr"
cat >"$devkit/scripts/squad-worker.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == --list ]] || exit 2
for n in 1 2 3 4 5 6 7; do printf '%-12s %-7s %-10s pid %-7s %s\n' "worker-$n" omp dev "10$n" "Task $n"; done
EOF
chmod +x "$devkit/scripts/squad-worker.sh"

# 3. /to by number (herdr) and by label prefix (tmux): exact args; ack; current.
reset_fake
fixture "$(upd 30 42 private "/to $n_a hello there")"
run_once
expected="$(argv_line herdr pane send-text p_1 "[telegram] hello there")
$(argv_line herdr pane send-keys p_1 Enter)"
[[ "$(cat "$inject")" == "$expected" ]] || { cat "$inject" >&2; fail; }
[[ "$(sent_texts)" == "→ projA/manager-1" ]] || fail
fixture "$(upd 31 42 private "/to projB hi")"
: >"$inject"
run_once
expected="$(argv_line tmux -S /tmp/tmux-501/default send-keys -t %5 -l "[telegram] hi")
$(argv_line tmux -S /tmp/tmux-501/default send-keys -t %5 Enter)"
[[ "$(cat "$inject")" == "$expected" ]] || { cat "$inject" >&2; fail; }

# 4. Plain text goes to the current manager (projB).
reset_fake
fixture "$(upd 40 42 private "just text")"
run_once
[[ "$(sed -n 1p "$inject")" == "$(argv_line tmux -S /tmp/tmux-501/default send-keys -t %5 -l "[telegram] just text")" ]] || { cat "$inject" >&2; fail; }
# No current manager: asked to choose.
rm -f "$state/current"
reset_fake
fixture "$(upd 41 42 private "orphan")"
run_once
[[ ! -s "$inject" && "$(sent_texts)" == *"/list"* ]] || fail

# 5. A reply to a bot message routes to the manager it came from.
reset_fake
fixture "$(upd 50 42 private "/to $n_a first")"
run_once
a_msg="$(awk -F '\t' '$2 == "projA/manager-1" { id = $1 } END { print id }' "$state/msgmap")"
[[ "$a_msg" =~ ^[0-9]+$ ]] || fail
printf '%s\n' "$pid_b" >"$state/current"
reset_fake
fixture "$(upd 51 42 private "ok push" "$a_msg" true)"
run_once
[[ "$(sed -n 1p "$inject")" == "$(argv_line herdr pane send-text p_1 "[telegram] ok push")" ]] || { cat "$inject" >&2; fail; }
[[ "$(cat "$state/current")" == "$pid_b" ]] || fail
reset_fake
fixture "$(upd 52 42 private "lost" 999999 true)"
run_once
[[ ! -s "$inject" && "$(sent_texts)" == *"don't know"* ]] || fail
reset_fake
fixture "$(upd 53 42 private "own message reply" 999999 false)"
run_once
[[ "$(sed -n 1p "$inject")" == *"tmux"*"[telegram] own message reply"* ]] || fail # not a bot message: current manager

# 5b. B2: a reply routes by exact label only. proj/manager-1 is dead and
# proj/manager-10 is alive: a reply to a manager-1 message is not delivered.
sleep 300 & pid_e=$!
keep_pids+=("$pid_e")
tg_registry_write proj/manager-10 manager-10 "$temp_directory/ws/proj" "$pid_e" claude
printf '7001\tproj/manager-1\n' >>"$state/msgmap"
reset_fake
fixture "$(upd 54 42 private "wrong target" 7001 true)"
run_once
[[ ! -s "$inject" ]] || { cat "$inject" >&2; fail; }
[[ "$(sent_texts)" == "proj/manager-1 is no longer running." ]] || { sent_texts >&2; fail; }
tg_registry_remove "$pid_e"
kill "$pid_e" 2>/dev/null || true

# 5c. N6: a bare answer goes in without the prefix; anything else keeps it.
for ans in 1 y N yes no 9; do
  reset_fake
  fixture "$(upd 55 42 private "/to $n_a $ans")"
  run_once
  [[ "$(sed -n 1p "$inject")" == "$(argv_line herdr pane send-text p_1 "$ans")" ]] || { cat "$inject" >&2; fail; }
done
for ans in 10 maybe "y please" 0; do
  reset_fake
  fixture "$(upd 56 42 private "/to $n_a $ans")"
  run_once
  [[ "$(sed -n 1p "$inject")" == "$(argv_line herdr pane send-text p_1 "[telegram] $ans")" ]] || { cat "$inject" >&2; fail; }
done

# 6. Pane kind none: not reachable, nothing injected.
reset_fake
fixture "$(upd 60 42 private "/to projC hi")"
run_once
[[ ! -s "$inject" ]] || fail
[[ "$(sent_texts)" == "projC/manager-1 is not reachable: start squad-devkit inside herdr or tmux" ]] || { sent_texts >&2; fail; }

# 7. ESC, control characters, bidi marks and newlines never reach the pane.
reset_fake
rlo="$(printf '\342\200\256')"
fixture "$(upd 70 42 private "/to projB a"$'\033'"[31mb"$'\007'"c"$'\n'"d${rlo}e"$'\003'"")"
run_once
[[ "$(sed -n 1p "$inject")" == "$(argv_line tmux -S /tmp/tmux-501/default send-keys -t %5 -l "[telegram] abc de")" ]] || { cat "$inject" >&2; fail; }
[[ "$(sed -n 1p "$inject")" != *$'\033'* ]] || fail
# Unknown slash commands are not forwarded.
reset_fake
fixture "$(upd 71 42 private "/clear")"
run_once
[[ ! -s "$inject" && "$(sent_texts)" == *"Unknown command"* ]] || fail

# 8. 2001 characters are rejected; 2000 pass.
reset_fake
big="$(printf 'x%.0s' $(seq 1 2001))"
fixture "$(upd 80 42 private "/to projB $big")"
run_once
[[ ! -s "$inject" && "$(sent_texts)" == *"too long"* ]] || fail
reset_fake
ok_text="$(printf 'x%.0s' $(seq 1 1990))"
fixture "$(upd 81 42 private "/to projB $ok_text")"
run_once
[[ "$(sed -n 1p "$inject")" == *"[telegram] $ok_text>" ]] || fail

# 9. /help.
reset_fake
fixture "$(upd 90 42 private "/help")"
run_once
[[ "$(sent_texts)" == *"/list"*"/to"*"/help"* ]] || fail

# 9b. Redaction: every secret/PII pattern is replaced; SHAs, UUIDs, dates and
# paths are untouched. Spool files hold no secret; outbound sends are redacted.
redact() { tg_redact "$1"; }
priv="$(printf '%s\n' '-----BEGIN RSA PRIVATE KEY-----' 'MIIEsecretmaterial' '-----END RSA PRIVATE KEY-----')"
[[ "$(redact "$priv")" == "[REDACTED:private-key]" ]] || fail
[[ "$(redact "bot 123456789:ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghi")" == "bot [REDACTED:telegram-token]" ]] || fail
[[ "$(redact "key sk-ant-abcdefghijklmnop")" == "key [REDACTED:api-key]" ]] || fail
[[ "$(redact "key sk-abcdefghijklmnopqrstu")" == "key [REDACTED:api-key]" ]] || fail
[[ "$(redact "g ghp_abcdefghijklmnopqrstuvwx")" == "g [REDACTED:git-token]" ]] || fail
[[ "$(redact "g github_pat_abcdefghijklmnopqrstuv")" == "g [REDACTED:git-token]" ]] || fail
[[ "$(redact "g glpat-abcdefghijklmnopqrstuv")" == "g [REDACTED:git-token]" ]] || fail
[[ "$(redact "s xoxb-1234567890")" == "s [REDACTED:slack-token]" ]] || fail
[[ "$(redact "a AKIAABCDEFGHIJKLMNOP")" == "a [REDACTED:aws-key]" ]] || fail
google_key="AIza$(printf 'A%.0s' $(seq 1 35))"
[[ "$(redact "g $google_key")" == "g [REDACTED:google-key]" ]] || fail
[[ "$(redact "j eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.abcdefghijkl")" == "j [REDACTED:jwt]" ]] || fail
[[ "$(redact "Authorization: Bearer abcdefghijklmno")" == "Authorization: Bearer [REDACTED:auth]" ]] || fail
[[ "$(redact "password=hunter2")" == "password=[REDACTED:secret]" ]] || fail
[[ "$(redact "token=abcd1234")" == "token=[REDACTED:secret]" ]] || fail
[[ "$(redact "PGPASSWORD=s3cretpw")" == "PGPASSWORD=[REDACTED:secret]" ]] || fail
[[ "$(redact '{"password": "hunter2"}')" == '{"password": "[REDACTED:secret]"}' ]] || fail
[[ "$(redact '{"apiKey":"abcd1234efgh"}')" == '{"apiKey":"[REDACTED:secret]"}' ]] || fail
[[ "$(redact "api_key: \"abcd1234\"")" == "api_key: \"[REDACTED:secret]\"" ]] || fail
[[ "$(redact "mysql -uroot -p'S3cret!' db")" == "mysql -uroot -p'[REDACTED:secret]' db" ]] || fail
[[ "$(redact "mysqldump -pS3cret db")" == "mysqldump -p[REDACTED:secret] db" ]] || fail
[[ "$(redact "mysql -uroot -P3306 db")" == "mysql -uroot -P3306 db" ]] || fail
[[ "$(redact "mysql -uroot -p db")" == "mysql -uroot -p db" ]] || fail
truncated_priv="$(printf '%s\n' '-----BEGIN RSA PRIVATE KEY-----' 'MIIEsecretmaterial')"
[[ "$(redact "$truncated_priv")" == "[REDACTED:private-key]" ]] || fail
[[ "$(redact "https://alice:pw12345@example.com/x")" == "https://[REDACTED:credentials]@example.com/x" ]] || fail
[[ "$(redact "mail a.b@example.com")" == "mail [REDACTED:email]" ]] || fail
[[ "$(redact "call 0912345678")" == "call [REDACTED:phone]" ]] || fail
[[ "$(redact "call +84987654321")" == "call [REDACTED:phone]" ]] || fail
[[ "$(redact "cccd 012345678901")" == "cccd [REDACTED:id-number]" ]] || fail
safe_text="sha 0123456789abcdef0123456789abcdef01234567 uuid 550e8400-e29b-41d4-a716-446655440000 date 2026-12-07 path /Users/x/src/a.rs:42"
[[ "$(redact "$safe_text")" == "$safe_text" ]] || fail
# A spooled message never stores the secret on disk.
reset_fake
rm -rf "$state/outbox"
spool_secret='token=supersecret123 mail a.b@example.com ghp_abcdefghijklmnopqrstuvwx'
tg_spool_put projA/manager-1 reply "$spool_secret"
spool_file="$(find "$state/outbox" -maxdepth 1 -name '*.json' | head -n 1)"
[[ -f "$spool_file" ]] || fail
if grep -q 'supersecret123\|a\.b@example\.com\|ghp_' "$spool_file"; then fail; fi
grep -q '\[REDACTED:secret\]' "$spool_file" || fail
rm -rf "$state/outbox"
# TELEGRAM_REDACT=0 sends text as is.
cfg_redact_backup="$(cat "$SQUAD_DEVKIT_TELEGRAM_CONFIG")"
printf '%s\nTELEGRAM_REDACT=0\n' "$cfg_redact_backup" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
[[ "$(tg_redact "mail a.b@example.com")" == "mail a.b@example.com" ]] || fail
printf '%s\n' "$cfg_redact_backup" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
[[ "$(tg_redact "mail a.b@example.com")" == "mail [REDACTED:email]" ]] || fail
# Notification hook: queues a permission prompt unless TELEGRAM_NOTIFY_WAITING=0.
cfg_backup="$(cat "$SQUAD_DEVKIT_TELEGRAM_CONFIG")"
printf '{"message":"Claude needs your permission to use Bash"}' | bash "$repo_root/scripts/lib/squad-telegram-hook.sh" notification projA/manager-1
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || fail
rm -rf "$state/outbox"
printf '%s\nTELEGRAM_NOTIFY_WAITING=0\n' "$cfg_backup" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
printf '{"message":"Claude needs your permission to use Bash"}' | bash "$repo_root/scripts/lib/squad-telegram-hook.sh" notification projA/manager-1
[[ "$(find "$state/outbox" -name '*.json' 2>/dev/null | wc -l | tr -d ' ')" == 0 ]] || fail
printf '%s\n' "$cfg_backup" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
rm -rf "$state/outbox"
# Stop hook with TELEGRAM_NOTIFY_REPLY=telegram: only a turn started from Telegram is pushed.
hook_tr="$temp_directory/hook-transcript.jsonl"
printf '%s\n' '{"type":"user","message":{"content":"local prompt"}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"local answer"}]}}' >"$hook_tr"
printf '%s\nTELEGRAM_NOTIFY_REPLY=telegram\n' "$cfg_backup" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
printf '{"transcript_path":"%s"}' "$hook_tr" | bash "$repo_root/scripts/lib/squad-telegram-hook.sh" stop projA/manager-1
[[ "$(find "$state/outbox" -name '*.json' 2>/dev/null | wc -l | tr -d ' ')" == 0 ]] || fail
printf '%s\n' '{"type":"user","message":{"content":"[telegram] remote prompt"}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"remote answer"}]}}' >"$hook_tr"
printf '{"transcript_path":"%s"}' "$hook_tr" | bash "$repo_root/scripts/lib/squad-telegram-hook.sh" stop projA/manager-1
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || fail
rm -rf "$state/outbox"
# Default (all): a local turn is pushed too.
printf '%s\n' "$cfg_backup" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
printf '%s\n' '{"type":"user","message":{"content":"local prompt"}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"local answer"}]}}' >"$hook_tr"
printf '{"transcript_path":"%s"}' "$hook_tr" | bash "$repo_root/scripts/lib/squad-telegram-hook.sh" stop projA/manager-1
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || fail
rm -rf "$state/outbox"

# 10. Outbox: by default only metadata leaves; with TELEGRAM_PUSH_CONTENT=1 the
# (redacted) text is sent with prefixes and escaped HTML, deleted on 200, kept
# on failure.
reset_fake
tg_spool_put projA/manager-1 reply "secret reply body"
tg_spool_put "proj<X>/m" worker $'dev done\nsecond line'
run_once
out="$(sent_texts)"
[[ "$out" == *"Finished a turn. Tap Summary or /read to view."* && "$out" != *"secret reply body"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"🔧 dev done"* && "$out" != *"second line"* ]] || { echo "$out" >&2; fail; }
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42" "TELEGRAM_PUSH_CONTENT=1"
reset_fake
rm -rf "$state/outbox"
tg_spool_put projA/manager-1 reply 'a <b> & "q"'
tg_spool_put projA/manager-1 waiting "needs input"
tg_spool_put "proj<X>/m" worker "dev done"
run_once
[[ "$(sent_count)" == 3 ]] || fail
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 0 ]] || fail
mapfile_texts="$(sent_texts)"
[[ "$(printf '%s\n' "$mapfile_texts" | sed -n 1,2p)" == $'<b>projA/manager-1</b>\na &lt;b&gt; &amp; "q"' ]] || { printf '%s\n' "$mapfile_texts" >&2; fail; }
[[ "$(printf '%s\n' "$mapfile_texts" | sed -n 3,4p)" == $'<b>projA/manager-1</b>\n⏳ waiting: needs input' ]] || fail
[[ "$(printf '%s\n' "$mapfile_texts" | sed -n 5,6p)" == $'<b>proj&lt;X&gt;/m</b>\n🔧 dev done' ]] || fail
reset_fake
touch "$FAKE_DIR/fail_send"
tg_spool_put projA/manager-1 reply "keep me"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || fail
rm -f "$FAKE_DIR/fail_send"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 0 ]] || fail
[[ "$(sent_texts)" == *"keep me"* ]] || fail
# Outbound content is redacted too.
reset_fake
tg_spool_put projA/manager-1 reply "visible password=hunter2"
run_once
[[ "$(sent_texts)" == *"password=[REDACTED:secret]"* && "$(sent_texts)" != *hunter2* ]] || { sent_texts >&2; fail; }
# Long text with many escapes is split below 4096 characters, entities intact.
reset_fake
tg_spool_put projA/manager-1 reply "$(printf '&%.0s' $(seq 1 3000))"
run_once
chunks="$(sent_count)"
((chunks > 1)) || fail
[[ "$(jq -r 'select(.method == "sendMessage") | .body.text | length' "$calls" | sort -n | tail -n 1)" -le 4096 ]] || fail
[[ "$(jq -r 'select(.method == "sendMessage") | .body.text' "$calls" | tr -d '\n' | grep -o '&amp;' | wc -l | tr -d ' ')" == 3000 ]] || fail
# Network down: the loop survives (once mode) and the outbox is kept.
reset_fake
touch "$FAKE_DIR/netdown"
tg_spool_put projA/manager-1 reply "later"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || fail
rm -f "$FAKE_DIR/netdown"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 0 ]] || fail

# 10b. N1: poll getUpdates with timeout 1 while the outbox holds messages, 25 otherwise.
reset_fake
run_once
[[ "$(jq -r 'select(.method == "getUpdates") | .body.timeout' "$calls")" == 25 ]] || fail
reset_fake
tg_spool_put projA/manager-1 reply "queued"
run_once
[[ "$(jq -r 'select(.method == "getUpdates") | .body.timeout' "$calls")" == 1 ]] || fail

# 10c. N2: a permanent 4xx drops the file and does not block the next one;
# 429 and 5xx keep it.
reset_fake
rm -rf "$state/outbox"
echo 400 >"$FAKE_DIR/fail_send"
tg_spool_put projA/manager-1 reply "rejected"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 0 ]] || fail
grep -q 'dropped-rejected' "$state/daemon.log" || fail
reset_fake
echo 429 >"$FAKE_DIR/fail_send"
tg_spool_put projA/manager-1 reply "slow down"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || fail
# A rejected message does not block the one behind it.
reset_fake
rm -rf "$state/outbox"
echo "bad one" >"$FAKE_DIR/fail_match"
tg_spool_put projA/manager-1 reply "bad one"
sleep 1
tg_spool_put projA/manager-1 reply "good one"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 0 ]] || fail
[[ "$(sent_texts)" == *"good one"* ]] || fail
# A partly sent message is dropped after 3 tries, never retried forever.
reset_fake
rm -rf "$state/outbox"
tg_spool_put projA/manager-1 reply "$(printf '&%.0s' $(seq 1 3000))"
for _ in 1 2; do
  echo 1 >"$FAKE_DIR/send_budget"
  run_once
  [[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 1 ]] || { tail -8 "$state/daemon.log" >&2; fail; }
done
echo 1 >"$FAKE_DIR/send_budget"
run_once
[[ "$(find "$state/outbox" -name '*.json' | wc -l | tr -d ' ')" == 0 ]] || fail
grep -q 'dropped-partial' "$state/daemon.log" || fail
rm -f "$FAKE_DIR/send_budget"

# 10d. N3: when the offset cannot be written, the batch is not handled.
reset_fake
rm -f "$state/offset"
mkdir "$state/offset.tmp"
fixture "$(upd 100 42 private "/help")"
run_once
rmdir "$state/offset.tmp"
[[ ! -s "$inject" && "$(sent_count)" == 0 ]] || fail
grep -q 'offset-write-failed' "$state/daemon.log" || fail

# Back to the default: no content pushed.
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"

# 11. Excluded workspaces are hidden from /list and cannot be targeted.
printf '%s\n' "$ws_b" >"$state/../telegram-exclude"
reset_fake
fixture "$(upd 110 42 private "/list")"
run_once
[[ "$(sent_texts)" == *projA* && "$(sent_texts)" != *projB* ]] || fail
reset_fake
fixture "$(upd 111 42 private "/to projB hi")"
run_once
[[ ! -s "$inject" ]] || fail
rm -f "$state/../telegram-exclude"
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42" "TELEGRAM_EXCLUDE=/nowhere:$ws_a"
reset_fake
fixture "$(upd 112 42 private "/list")"
run_once
[[ "$(sent_texts)" == *projB* && "$(sent_texts)" != *projA* ]] || fail
# N7: the separator rule holds, and on macOS case does not matter.
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42" "TELEGRAM_EXCLUDE=/a/hms"
tg_workspace_excluded /a/hms/sub || fail
tg_workspace_excluded /a/hms-tools && fail
if [[ "$(uname -s)" == Darwin ]]; then
  tg_workspace_excluded /A/HMS/Sub || fail
  tg_workspace_excluded /A/Hms-Tools && fail
fi
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"

# 12. The token is in no argv, no log, no state file, and the URL always had it.
[[ ! -e "$FAKE_DIR/badurl.log" ]] || fail
if grep -rq "FAKE" "$FAKE_DIR/argv.log" "$state"; then fail; fi
if grep -q "hello there\|just text" "$state/daemon.log"; then fail; fi
grep -q 'sent kind=reply label=projA/manager-1' "$state/daemon.log" || fail

# 13. Pairing: only the private chat that sends the code is saved.
rm -rf "$temp_directory/config" "$state"
setup() { # extra env via the caller
  printf '%s\n' "$token" | SQUAD_TELEGRAM_TOKEN_STDIN=1 SQUAD_TELEGRAM_TESTING=1 SQUAD_TELEGRAM_TEST_CODE=424242 \
    SQUAD_TELEGRAM_PAIR_TIMEOUT=2 bash "$daemon_script" setup
}
reset_fake
fixture "$(upd 130 88 private "000000")" "$(upd 131 55 group "424242")" "$(upd 132 77 private "424242")"
out="$(setup 2>&1)" || { echo "$out" >&2; fail; }
[[ "$out" == *"Pairing code: 424242"* && "$out" == *"Paired"* ]] || { echo "$out" >&2; fail; }
[[ "$(grep -c '^TELEGRAM_CHAT_ID=77$' "$SQUAD_DEVKIT_TELEGRAM_CONFIG")" == 1 ]] || fail
grep -q "^TELEGRAM_BOT_TOKEN=$token$" "$SQUAD_DEVKIT_TELEGRAM_CONFIG" || fail
[[ "$(file_mode "$SQUAD_DEVKIT_TELEGRAM_CONFIG")" == 600 && "$(file_mode "$(dirname "$SQUAD_DEVKIT_TELEGRAM_CONFIG")")" == 700 ]] || fail
[[ "$(jq -r 'select(.method == "sendMessage") | [.body.chat_id, .body.text] | join("|")' "$calls")" == "77|Paired" ]] || fail
[[ "$(cat "$state/offset")" == 133 ]] || fail
if jq -r '.body | tostring' "$calls" | grep -q 424242; then fail; fi # the code is never sent to Telegram
# A wrong code saves nothing.
rm -rf "$temp_directory/config" "$state"
reset_fake
fixture "$(upd 140 77 private "123456")"
status=0
out="$(setup 2>&1)" || status=$?
[[ "$status" != 0 && "$out" == *"nothing saved"* ]] || fail
[[ ! -e "$SQUAD_DEVKIT_TELEGRAM_CONFIG" ]] || fail
[[ "$(sent_count)" == 0 ]] || fail
# B1: 30 wrong codes in one batch, then the right one: aborts, saves nothing.
rm -rf "$temp_directory/config" "$state"
reset_fake
wrong_batch=()
for i in $(seq 1 30); do wrong_batch+=("$(upd $((200 + i)) 77 private "11111$((i % 10))")"); done
wrong_batch+=("$(upd 240 77 private "424242")")
fixture "${wrong_batch[@]}"
status=0
out="$(setup 2>&1)" || status=$?
[[ "$status" != 0 && "$out" == *"Too many wrong codes"* ]] || { echo "$out" >&2; fail; }
[[ ! -e "$SQUAD_DEVKIT_TELEGRAM_CONFIG" ]] || fail
# B1: a correct code queued before setup began is ignored.
rm -rf "$temp_directory/config" "$state"
reset_fake
printf '%s\n' "$(upd 300 77 private "424242")" | jq -sc '{ok: true, result: .}' >"$FAKE_DIR/backlog.json"
status=0
out="$(setup 2>&1)" || status=$?
[[ "$status" != 0 && "$out" == *"nothing saved"* && ! -e "$SQUAD_DEVKIT_TELEGRAM_CONFIG" ]] || { echo "$out" >&2; fail; }
# N8: the test code is ignored without SQUAD_TELEGRAM_TESTING=1.
rm -rf "$temp_directory/config" "$state"
reset_fake
out="$(printf '%s\n' "$token" | SQUAD_TELEGRAM_TOKEN_STDIN=1 SQUAD_TELEGRAM_TEST_CODE=424242 SQUAD_TELEGRAM_PAIR_TIMEOUT=1 bash "$daemon_script" setup 2>&1)" || true
[[ "$out" != *"Pairing code: 424242"* && "$out" =~ Pairing\ code:\ [0-9]{6} ]] || { echo "$out" >&2; fail; }
# A bad token format is rejected before any network call.
reset_fake
status=0
printf 'not a token\n' | SQUAD_TELEGRAM_TOKEN_STDIN=1 bash "$daemon_script" setup >/dev/null 2>&1 || status=$?
[[ "$status" != 0 && ! -s "$calls" ]] || fail

# 14. start / status / stop on the pid file.
mkdir -p "$temp_directory/config"
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"
HERDR_PANE_ID=p_1 tg_registry_write projA/manager-1 manager-1 "$ws_a" "$pid_a" claude
tg_registry_write projD/manager-1 manager-1 "$temp_directory/ws/projD" "$pid_d" claude
reset_fake
out="$(bash "$daemon_script" status)"
[[ "$out" == *"daemon: stopped"* && "$out" == *"paired: yes"* && "$out" == *projA/manager-1* && "$out" != *projD* ]] || { echo "$out" >&2; fail; }
[[ "$out" != *FAKE* && "$out" != *42* ]] || fail
out="$(bash "$daemon_script" start)" || { cat "$state/daemon.log" >&2; fail; }
[[ "$out" == Started* ]] || { echo "$out" >&2; fail; }
daemon_pid="$(cat "$state/daemon.pid")"
kill -0 "$daemon_pid" || fail
status=0
out="$(bash "$daemon_script" start)" || status=$?
[[ "$status" == 0 && "$out" == "Already running (pid $daemon_pid)" ]] || { echo "$out" >&2; fail; }
out="$(bash "$daemon_script" status)"
[[ "$out" == *"daemon: running (pid $daemon_pid)"* && "$out" != *FAKE* ]] || fail
# N4: a second foreground run cannot take the lock; the first stays alone.
[[ -d "$state/daemon.lock" ]] || fail
out="$(bash "$daemon_script" run 2>&1)" || true
[[ "$out" == "Already running (pid $daemon_pid)" && "$(cat "$state/daemon.pid")" == "$daemon_pid" ]] || { echo "$out" >&2; fail; }
# N9: setup refuses while the daemon runs.
reset_fake
status=0
out="$(printf '%s\n' "$token" | SQUAD_TELEGRAM_TOKEN_STDIN=1 bash "$daemon_script" setup 2>&1)" || status=$?
[[ "$status" != 0 && "$out" == *"stop the daemon first"* && "$(grep -c getMe "$calls" || true)" == 0 ]] || { echo "$out" >&2; fail; }
[[ "$(file_mode "$state/daemon.pid")" == 600 || "$(file_mode "$state/daemon.pid")" == 644 ]] || true
[[ "$(file_mode "$state/daemon.log")" == 600 ]] || fail
out="$(bash "$daemon_script" stop)"
[[ "$out" == Stopped ]] || fail
[[ ! -e "$state/daemon.pid" && ! -e "$state/daemon.lock" ]] || fail
if kill -0 "$daemon_pid" 2>/dev/null; then fail; fi
[[ "$(bash "$daemon_script" stop)" == "Not running" ]] || fail
[[ "$(bash "$daemon_script" status)" == *"daemon: stopped"* ]] || fail

# Auto-discovery of live herdr agents + /read + /key + auto-reply watcher + callback buttons.
cat >"$bin/herdr" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == agent && "${2:-}" == list ]]; then
  st="$(cat "$FAKE_DIR/herdr_status" 2>/dev/null || echo idle)"
  seq="$(cat "$FAKE_DIR/herdr_seq" 2>/dev/null || echo 10)"
  printf '{"result":{"agents":[{"pane_id":"w1:p99","agent":"agy","agent_status":"%s","state_change_seq":%s,"cwd":"/tmp/ws-herdr","terminal_title_stripped":"Demo Agent"}]}}\n' "$st" "$seq"
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == read ]]; then
  printf '[telegram] hello herdr\nAll done! Updated 2 files.\n────────────────────────────────────────────────\n>\n────────────────────────────────────────────────\n● [18:23:12] npm run preview running\n❯\n'
  exit 0
fi
printf 'herdr' >>"$FAKE_DIR/inject.log"
printf ' <%s>' "$@" >>"$FAKE_DIR/inject.log"
printf '\n' >>"$FAKE_DIR/inject.log"
EOF
chmod +x "$bin/herdr"
reset_fake
fixture "$(upd 300 42 private "/list")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
list="$(sent_texts)"
[[ "$list" == *"⚪ "*". <b>herdr/w1:p99</b> — Demo Agent"* ]] || { echo "$list" >&2; fail; }
reset_fake
echo working >"$FAKE_DIR/herdr_status"
echo 10 >"$FAKE_DIR/herdr_seq"
fixture "$(upd 301 42 private "/to herdr/w1:p99 hello herdr")" \
  "$(upd 302 42 private "/read")" \
  "$(upd 340 42 private "/summary")" \
  "$(upd 303 42 private "/key Esc")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] hello herdr>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-keys> <w1:p99> <esc>' "$inject" || { cat "$inject" >&2; fail; }
[[ "$(sent_texts)" == *"/read is only available for panes started by squad-devkit."* ]] || { sent_texts >&2; fail; }
[[ "$(sent_texts)" == *"/summary is only available for panes started by squad-devkit."* ]] || { sent_texts >&2; fail; }
[[ "$(sent_texts)" != *"All done! Updated 2 files."* ]] || { sent_texts >&2; fail; }
# Turn finishes (working -> idle, seq bumps): metadata only by default, buttons attached.
reset_fake
echo idle >"$FAKE_DIR/herdr_status"
echo 11 >"$FAKE_DIR/herdr_seq"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
[[ "$(sent_texts)" == *"herdr/w1:p99 finished."* ]] || { sent_texts >&2; fail; }
[[ "$(sent_texts)" != *"All done!"* && "$(sent_texts)" != *"────────"* && "$(sent_texts)" != *"npm run preview running"* ]] || { sent_texts >&2; fail; }
jq -e 'select(.method == "sendMessage") | .body.reply_markup.inline_keyboard[0][0].callback_data == "act:continue:herdr/w1:p99"' "$calls" >/dev/null || { cat "$calls" >&2; fail; }
# Tapping the Continue inline button sends "tiếp tục" to that pane and answers the callback.
reset_fake
cb_upd='{"update_id":304,"callback_query":{"id":"cb-1","from":{"id":42,"is_bot":false},"message":{"message_id":900,"chat":{"id":42,"type":"private"}},"data":"act:continue:herdr/w1:p99"}}'
fixture "$cb_upd"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] tiếp tục>' "$inject" || { cat "$inject" >&2; fail; }
jq -e 'select(.method == "answerCallbackQuery") | .body.callback_query_id == "cb-1"' "$calls" >/dev/null || { cat "$calls" >&2; fail; }
# With TELEGRAM_PUSH_CONTENT=1 the watch sends the redacted pane text again.
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42" "TELEGRAM_PUSH_CONTENT=1"
reset_fake
echo idle >"$FAKE_DIR/herdr_status"
echo 12 >"$FAKE_DIR/herdr_seq"
fixture "$(upd 341 42 private "/to herdr/w1:p99 again")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
echo 13 >"$FAKE_DIR/herdr_seq"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
[[ "$(sent_texts)" == *"All done! Updated 2 files."* ]] || { sent_texts >&2; fail; }
[[ "$(sent_texts)" != *"────────"* && "$(sent_texts)" != *"npm run preview running"* ]] || { sent_texts >&2; fail; }
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"

# Tab-label resolution, fresh latest prompt over stale Claude title (including NBSP + skipping /compact), case-insensitive /to, and /name (/rename).
cat >"$bin/herdr" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == agent && "${2:-}" == list ]]; then
  printf '{"result":{"agents":[{"pane_id":"w1:p99","tab_id":"w1:t9","agent":"claude","agent_status":"idle","state_change_seq":12,"cwd":"/tmp/ws-herdr","terminal_title_stripped":"Ancient Stale Title"}]}}\n'
  exit 0
fi
if [[ "${1:-}" == tab && "${2:-}" == list ]]; then
  printf '{"result":{"tabs":[{"tab_id":"w1:t9","label":"Demo Tab"}]}}\n'
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == list ]]; then
  printf '{"result":{"panes":[{"pane_id":"w1:p99","label":""}]}}\n'
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == read ]]; then
  printf '❯\xc2\xa0[telegram] build chat app\nDone building.\n❯\xc2\xa0/compact\n>\n'
  exit 0
fi
printf 'herdr' >>"$FAKE_DIR/inject.log"
printf ' <%s>' "$@" >>"$FAKE_DIR/inject.log"
printf '\n' >>"$FAKE_DIR/inject.log"
EOF
chmod +x "$bin/herdr"
reset_fake
fixture "$(upd 305 42 private "/list")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
list="$(sent_texts)"
[[ "$list" == *"⚪ "*". <b>Demo-Tab</b> — &gt; build chat app"* && "$list" != *"Ancient Stale Title"* ]] || { echo "$list" >&2; fail; }

# Case-insensitive prefix /to, bare pane ID /to, and direct /<name|n> shortcut (with and without message).
reset_fake
fixture "$(upd 306 42 private "/to demo hello prefix")" \
  "$(upd 307 42 private "/to w1:p99 hello id")" \
  "$(upd 308 42 private "/demo hello shortcut")" \
  "$(upd 309 42 private "/demo_tab hello underscore")" \
  "$(upd 310 42 private "/2 hello number")" \
  "$(upd 311 42 private "/demo")" \
  "$(upd 312 42 private "follow up after switch")" \
  "$(upd 313 42 private "/nonexistenttab")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] hello prefix>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] hello id>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] hello shortcut>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] hello underscore>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] hello number>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] follow up after switch>' "$inject" || { cat "$inject" >&2; fail; }
out="$(sent_texts)"
[[ "$out" == *"Đã chuyển sang Demo-Tab"* && "$out" == *"Unknown command"* ]] || { echo "$out" >&2; fail; }

# /name rejects pure digits, sets persistent alias + herdr pane rename, and '-' clears it.
reset_fake
fixture "$(upd 314 42 private "/name demo 123")" \
  "$(upd 315 42 private "/name demo mybot")" \
  "$(upd 316 42 private "/list")" \
  "$(upd 317 42 private "/to MYBOT ping")" \
  "$(upd 318 42 private "/name mybot -")" \
  "$(upd 319 42 private "/list")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
out="$(sent_texts)"
[[ "$out" == *"not all digits"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"Renamed Demo-Tab → mybot"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"<b>mybot</b> — &gt; build chat app"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"Cleared custom name for mybot"* ]] || { echo "$out" >&2; fail; }
grep -qF 'herdr <pane> <rename> <w1:p99> <mybot>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <send-text> <w1:p99> <[telegram] ping>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <rename> <w1:p99> <--clear>' "$inject" || { cat "$inject" >&2; fail; }

# /new (default squad-devkit, agy skip-permission, claude, codex, exclude guard) and /close (confirm + cancel + force).
for tool in squad-devkit agy claude codex; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/$tool"
  chmod +x "$bin/$tool"
done
mkdir -p "$temp_directory/roots/appchat/.git" "$temp_directory/roots/secret-proj/.git" "$temp_directory/genws"
printf '%s\n' "$temp_directory/roots/secret-proj" >>"$(dirname "$state")/telegram-exclude"
cat >"$bin/herdr" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == workspace && "${2:-}" == list ]]; then
  printf '{"result":{"workspaces":[{"workspace_id":"w1","focused":true}]}}\n'
  exit 0
fi
if [[ "${1:-}" == tab && "${2:-}" == create ]]; then
  printf 'herdr' >>"$FAKE_DIR/inject.log"
  printf ' <%s>' "$@" >>"$FAKE_DIR/inject.log"
  printf '\n' >>"$FAKE_DIR/inject.log"
  printf '{"result":{"tab":{"tab_id":"w1:t20"},"root_pane":{"pane_id":"w1:p101"}}}\n'
  exit 0
fi
if [[ "${1:-}" == agent && "${2:-}" == list ]]; then
  printf '{"result":{"agents":[{"pane_id":"w1:p99","tab_id":"w1:t9","agent":"agy","agent_status":"idle","state_change_seq":12,"cwd":"/tmp/ws-herdr","terminal_title_stripped":"agy --dangerously-skip-permissions"}]}}\n'
  exit 0
fi
if [[ "${1:-}" == tab && "${2:-}" == list ]]; then
  printf '{"result":{"tabs":[{"tab_id":"w1:t9","label":"Demo Tab"}]}}\n'
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == list ]]; then
  printf '{"result":{"panes":[{"pane_id":"w1:p99","label":""}]}}\n'
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == read ]]; then
  printf '> [telegram] build chat app\nDone building.\n>\n'
  exit 0
fi
printf 'herdr' >>"$FAKE_DIR/inject.log"
printf ' <%s>' "$@" >>"$FAKE_DIR/inject.log"
printf '\n' >>"$FAKE_DIR/inject.log"
EOF
chmod +x "$bin/herdr"

# /new default (squad-devkit), agy (no skip-permissions), codex with custom tab
# name, claude with the guard --settings, claude-yolo rejected, excluded block.
reset_fake
fixture "$(upd 320 42 private "/new")" \
  "$(upd 321 42 private "/new agy appchat mychat")" \
  "$(upd 322 42 private "/new codex - codex-lab")" \
  "$(upd 323 42 private "/new secret-proj")" \
  "$(upd 324 42 private "/new agy - 123")" \
  "$(upd 330 42 private "/new claude - myclaude")" \
  "$(upd 331 42 private "/new claude-yolo - nope")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force \
  SQUAD_DEVKIT_PROJECT_ROOT="$temp_directory/roots" \
  SQUAD_DEVKIT_GENERAL_WORKSPACE="$temp_directory/genws" \
  run_once
out="$(sent_texts)"
appchat_real="$(cd "$temp_directory/roots/appchat" && pwd -P)"
genws_real="$(cd "$temp_directory/genws" && pwd -P)"
grep -qF "herdr <tab> <create> <--workspace> <w1> <--cwd> <$genws_real> <--label> <squad-devkit> <--no-focus>" "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <run> <w1:p101> <squad-devkit>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF "herdr <tab> <create> <--workspace> <w1> <--cwd> <$appchat_real> <--label> <mychat> <--no-focus>" "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <run> <w1:p101> <agy>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF "herdr <tab> <create> <--workspace> <w1> <--cwd> <$genws_real> <--label> <codex-lab> <--no-focus>" "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <run> <w1:p101> <codex>' "$inject" || { cat "$inject" >&2; fail; }
grep -qF 'herdr <pane> <run> <w1:p101> <claude --settings' "$inject" || { cat "$inject" >&2; fail; }
[[ "$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$state/guard-settings.json")" == "$devkit/scripts/lib/squad-telegram-guard.sh" ]] || { cat "$state/guard-settings.json" >&2; fail; }
[[ "$(jq -r '.hooks.PreToolUse[0].hooks[0].timeout' "$state/guard-settings.json")" == 10 ]] || fail
[[ "$(file_mode "$state/guard-settings.json")" == 600 ]] || fail
! grep -qF "secret-proj" "$inject" || { cat "$inject" >&2; fail; }
! grep -qF 'herdr <pane> <run> <w1:p101> <claude-yolo' "$inject" || { cat "$inject" >&2; fail; }
[[ "$out" == *"excluded from Telegram"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"not all digits"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"Project 'claude-yolo' not found."* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"Đã mở tab mychat [agy]"* ]] || { echo "$out" >&2; fail; }
jq -se 'any(.[]; .method == "sendMessage" and .body.reply_markup.inline_keyboard[1][1].callback_data == "act:askclose:mychat")' "$calls" >/dev/null || { cat "$calls" >&2; fail; }

# TELEGRAM_GUARD=0 launches plain claude, without --settings.
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42" "TELEGRAM_GUARD=0"
reset_fake
fixture "$(upd 332 42 private "/new claude - noguard")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force \
  SQUAD_DEVKIT_PROJECT_ROOT="$temp_directory/roots" \
  SQUAD_DEVKIT_GENERAL_WORKSPACE="$temp_directory/genws" \
  run_once
grep -qF 'herdr <pane> <run> <w1:p101> <claude>' "$inject" || { cat "$inject" >&2; fail; }
! grep -qF '<claude --settings' "$inject" || { cat "$inject" >&2; fail; }
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"

# Guard settings cannot be written: /new claude is refused, no tab is opened.
chmod 400 "$state/guard-settings.json"
reset_fake
fixture "$(upd 333 42 private "/new claude - noguardsettings")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force \
  SQUAD_DEVKIT_PROJECT_ROOT="$temp_directory/roots" \
  SQUAD_DEVKIT_GENERAL_WORKSPACE="$temp_directory/genws" \
  run_once
out="$(sent_texts)"
[[ "$out" == *"Could not prepare the guard settings; not starting claude."* ]] || { echo "$out" >&2; fail; }
! grep -qF 'herdr <tab> <create>' "$inject" || { cat "$inject" >&2; fail; }
! grep -qF '<claude>' "$inject" || { cat "$inject" >&2; fail; }
chmod 600 "$state/guard-settings.json"

# /close asks confirmation via inline buttons; cancel does not close; confirm closes pane.
reset_fake
fixture "$(upd 325 42 private "/close demo")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
! grep -qF 'herdr <pane> <close>' "$inject" || { cat "$inject" >&2; fail; }
jq -se 'any(.[]; .method == "sendMessage" and .body.reply_markup.inline_keyboard[0][0].callback_data == "act:closeyes:herdr:w1:p99")' "$calls" >/dev/null || { cat "$calls" >&2; fail; }
jq -se 'any(.[]; .method == "sendMessage" and .body.reply_markup.inline_keyboard[0][1].callback_data == "act:closeno:herdr:w1:p99")' "$calls" >/dev/null || { cat "$calls" >&2; fail; }

reset_fake
cb_no='{"update_id":326,"callback_query":{"id":"cb-no","from":{"id":42,"is_bot":false},"message":{"message_id":901,"chat":{"id":42,"type":"private"}},"data":"act:closeno:herdr:w1:p99"}}'
cb_yes='{"update_id":327,"callback_query":{"id":"cb-yes","from":{"id":42,"is_bot":false},"message":{"message_id":901,"chat":{"id":42,"type":"private"}},"data":"act:closeyes:herdr:w1:p99"}}'
fixture "$cb_no" "$cb_yes"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
grep -qF 'herdr <pane> <close> <w1:p99>' "$inject" || { cat "$inject" >&2; fail; }
out="$(sent_texts)"
[[ "$out" == *"Đã hủy đóng tab."* && "$out" == *"Đã đóng Demo-Tab."* ]] || { echo "$out" >&2; fail; }

# /close -f closes immediately without confirmation.
reset_fake
fixture "$(upd 328 42 private "/close demo -f")"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
grep -qF 'herdr <pane> <close> <w1:p99>' "$inject" || { cat "$inject" >&2; fail; }

# Worker outbox notification resolves HERDR_PANE_ID to live tab name + context and adds Read/List buttons.
# Also verify a compacted/working Claude pane (no user prompt in scrollback) uses live pane prose instead of stale OSC title.
cat >"$bin/herdr" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == agent && "${2:-}" == list ]]; then
  printf '{"result":{"agents":[{"pane_id":"w1:p99","tab_id":"w1:t9","agent":"claude","agent_status":"working","state_change_seq":13,"cwd":"/tmp/ws-herdr","terminal_title_stripped":"Ancient Stale Title"}]}}\n'
  exit 0
fi
if [[ "${1:-}" == tab && "${2:-}" == list ]]; then
  printf '{"result":{"tabs":[{"tab_id":"w1:t9","label":"Demo Tab"}]}}\n'
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == list ]]; then
  printf '{"result":{"panes":[{"pane_id":"w1:p99","label":""}]}}\n'
  exit 0
fi
if [[ "${1:-}" == pane && "${2:-}" == read ]]; then
  printf '  ep015 render in progress:\n  - TTS step completed\n✻ Baked for 25s\n⏺ Checking status\n────────────────────────────────────────\n❯\xc2\xa0\n────────────────────────────────────────\n'
  exit 0
fi
EOF
chmod +x "$bin/herdr"
reset_fake
HERDR_PANE_ID=w1:p99 tg_spool_put ".squad-devkit/manager-2" worker $'Worker dev-1 (dev · claude): ✅ Done (exit 0)\n• Task: Build chat service\n• Project: appchat-demo\n• Summary: All tests passed.'
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
out="$(sent_texts)"
[[ "$out" == *"<b>Demo-Tab</b>"* && "$out" != *"ep015 render in progress"* && "$out" != *"Ancient Stale Title"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"🔧 Worker dev-1 (dev · claude): ✅ Done (exit 0)"* && "$out" != *"Task:"* ]] || { echo "$out" >&2; fail; }
jq -se 'any(.[]; .method == "sendMessage" and .body.reply_markup.inline_keyboard[0][0].callback_data == "act:summary:Demo-Tab")' "$calls" >/dev/null || { cat "$calls" >&2; fail; }
# With TELEGRAM_PUSH_CONTENT=1 the full (redacted) worker text and pane context go out.
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42" "TELEGRAM_PUSH_CONTENT=1"
reset_fake
HERDR_PANE_ID=w1:p99 tg_spool_put ".squad-devkit/manager-2" worker $'Worker dev-1 (dev · claude): ✅ Done (exit 0)\n• Task: Build chat service\n• Project: appchat-demo\n• Summary: All tests passed.'
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
out="$(sent_texts)"
[[ "$out" == *"<b>Demo-Tab · ep015 render in progress</b>"* && "$out" != *"Ancient Stale Title"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"• <b>Task:</b> Build chat service"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"• <b>Project:</b> appchat-demo"* ]] || { echo "$out" >&2; fail; }
[[ "$out" == *"• <b>Summary:</b> All tests passed."* ]] || { echo "$out" >&2; fail; }
write_config "TELEGRAM_BOT_TOKEN=$token" "TELEGRAM_CHAT_ID=42"

# Tapping 📝 Tóm tắt (act:summary:Demo-Tab) is refused for herdr-auto panes.
reset_fake
cb_sum='{"update_id":329,"callback_query":{"id":"cb-sum","from":{"id":42,"is_bot":false},"message":{"message_id":902,"chat":{"id":42,"type":"private"}},"data":"act:summary:Demo-Tab"}}'
fixture "$cb_sum"
SQUAD_TELEGRAM_HERDR_DISCOVER=force run_once
out="$(sent_texts)"
[[ "$out" == *"/summary is only available for panes started by squad-devkit."* ]] || { echo "$out" >&2; fail; }
[[ "$out" != *"ep015 render in progress"* ]] || { echo "$out" >&2; fail; }

# Unpaired: run refuses.
rm -f "$SQUAD_DEVKIT_TELEGRAM_CONFIG"
status=0
bash "$daemon_script" run >/dev/null 2>&1 || status=$?
[[ "$status" != 0 ]] || fail
[[ "$(bash "$daemon_script" status)" == *"paired: no"* ]] || fail
if grep -rq "FAKE" "$state" "$FAKE_DIR/argv.log"; then fail; fi

echo "squad_telegram_smoke: ok"
