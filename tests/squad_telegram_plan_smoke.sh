#!/usr/bin/env bash
# Telegram /plan: lists plan bundles and shows one bundle's status, in <pre>.
set -euo pipefail
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

# bash 3.2 (macOS) does not exit on a failed [[ ]] under set -e.
fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d "${TMPDIR:-/tmp}/telegram-plan.XXXXXX")" || exit 1
temp_directory="$(cd "$temp_directory" && pwd -P)"
trap 'rm -rf "$temp_directory"' EXIT

# A copy of the devkit: the daemon runs `plan` through squad-devkit.sh next to it.
devkit="$temp_directory/devkit"
mkdir -p "$devkit"
cp -R "$repo_root/scripts" "$devkit/scripts"
daemon_script="$devkit/scripts/squad-telegram.sh"

export HOME="$temp_directory/home"
export SQUAD_DEVKIT_TELEGRAM_CONFIG="$temp_directory/config/telegram.env"
export SQUAD_DEVKIT_TELEGRAM_STATE="$temp_directory/state/telegram"
export FAKE_DIR="$temp_directory/fake"
mkdir -p "$HOME" "$temp_directory/config" "$FAKE_DIR/updates" "$temp_directory/bin"
unset HERDR_PANE_ID TMUX_PANE TMUX SQUAD_DEVKIT_TELEGRAM SQUAD_DEVKIT_GHOSTTY_TERMINAL \
  WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ ITERM_SESSION_ID SQUAD_MANAGER_ID || true
bin="$temp_directory/bin"
token="123:FAKE"
calls="$FAKE_DIR/calls.log"

# --- fakes -----------------------------------------------------------------
cat >"$bin/curl" <<'EOF'
#!/usr/bin/env bash
# Fake curl: reads the -K config from stdin, records the body of each call.
cfg="$(cat)"
url="$(printf '%s\n' "$cfg" | sed -n 's/^url = "\(.*\)"$/\1/p')"
method="${url##*/}"
body="$(printf '%s\n' "$cfg" | sed -n 's/^data-binary = "\(.*\)"$/\1/p' | sed -E 's/\\(["\\])/\1/g')"
jq -nc --arg m "$method" --arg b "$body" '{method: $m, body: ($b | fromjson? // $b)}' >>"$FAKE_DIR/calls.log"
case "$method" in
  getUpdates)
    if [[ "$(printf '%s' "$body" | jq -r '.offset')" == -1 ]]; then
      printf '{"ok":true,"result":[]}'
      printf '\n200'
      exit 0
    fi
    n=$(($(cat "$FAKE_DIR/counter" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$FAKE_DIR/counter"
    if [[ -f "$FAKE_DIR/updates/$n.json" ]]; then cat "$FAKE_DIR/updates/$n.json"; else printf '{"ok":true,"result":[]}'; fi
    printf '\n200'
    ;;
  sendMessage)
    n=$(($(cat "$FAKE_DIR/msgid" 2>/dev/null || echo 1000) + 1))
    echo "$n" >"$FAKE_DIR/msgid"
    printf '{"ok":true,"result":{"message_id":%s}}\n200' "$n"
    ;;
  *) printf '{"ok":false}\n404' ;;
esac
EOF
chmod +x "$bin/curl"
export PATH="$bin:$PATH"

# --- helpers ---------------------------------------------------------------
upd() { # id chat type text
  jq -nc --argjson id "$1" --argjson chat "$2" --arg type "$3" --arg text "$4" \
    '{update_id: $id, message: ({message_id: ($id + 5000), from: {id: $chat, is_bot: false},
      chat: {id: $chat, type: $type}, text: $text})}'
}
fixture() { # update objects for the next getUpdates call
  local n=$(($(find "$FAKE_DIR/updates" -name '*.json' | wc -l) + 1))
  printf '%s\n' "$@" | jq -sc '{ok: true, result: .}' >"$FAKE_DIR/updates/$n.json"
}
reset_fake() {
  rm -rf "$FAKE_DIR/updates" "$FAKE_DIR/counter" "$calls"
  mkdir -p "$FAKE_DIR/updates"
  : >"$calls"
}
run_once() { SQUAD_TELEGRAM_ONCE=1 bash "$daemon_script" run; }
sent_texts() { jq -r 'select(.method == "sendMessage") | .body.text' "$calls"; }
sent_count() { jq -r 'select(.method == "sendMessage") | 1' "$calls" | grep -c . || true; }

printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=42\n' "$token" >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"

# --- plan bundles ----------------------------------------------------------
# A workspace with one bundle (demo) plus a ledger, and an empty one.
ws="$temp_directory/ws"
mkdir -p "$ws/.squad/plans/demo"
printf '# Plan: demo\n' >"$ws/.squad/plans/demo/plan.md"
printf 'ts\tworker\trun\tengine\tmodel\trole\tstatus\tcost\tfiles\tevidence\n' >"$ws/.squad/plans/demo/ledger.tsv"
printf '2026-12-11T09:00:00Z\tt-plan\t1\tcodex\tgpt-5\tdev\tcompleted\t$0.42\t3\tevidence/t-plan.md\n' \
  >>"$ws/.squad/plans/demo/ledger.tsv"
empty_ws="$temp_directory/empty"
mkdir -p "$empty_ws/.squad/plans"
export SQUAD_DEVKIT_WORKSPACE="$ws"

# 1. Unpaired chat and group chat are refused like every other command.
reset_fake
fixture "$(upd 10 99 private "/plan demo")" "$(upd 11 42 group "/plan demo")"
run_once
[[ "$(sent_count)" == 0 ]] || fail

# 2. Invalid slug is rejected before anything runs (no INDEX.md side effect).
reset_fake
fixture "$(upd 20 42 private "/plan ../x")"
run_once
[[ "$(sent_texts)" == "Invalid plan name." ]] || fail
[[ ! -e "$ws/.squad/plans/demo/INDEX.md" ]] || fail

# 3. /plan lists the bundle in monospace.
reset_fake
fixture "$(upd 30 42 private "/plan")"
run_once
list_text="$(sent_texts)"
[[ "$list_text" == "<pre>"*"</pre>" ]] || fail
[[ "$list_text" == *"demo"* && "$list_text" == *"completed"* ]] || fail

# 4. /plan demo shows the status table in <pre>.
reset_fake
fixture "$(upd 40 42 private "/plan demo")"
run_once
status_text="$(sent_texts)"
[[ "$status_text" == "<pre>"*"</pre>" ]] || fail
[[ "$status_text" == *"Plan status: demo"* ]] || fail
[[ "$status_text" == *"t-plan"* && "$status_text" == *"completed"* && "$status_text" == *"Runs: 1"* ]] || fail

# 5. Unknown slug reports the first error line.
reset_fake
fixture "$(upd 50 42 private "/plan nope")"
run_once
[[ "$(sent_texts)" == "Could not read the plan: Plan not found: nope" ]] || fail

# 6. Empty workspace reports that no bundle exists.
reset_fake
fixture "$(upd 60 42 private "/plan")"
SQUAD_DEVKIT_WORKSPACE="$empty_ws" run_once
[[ "$(sent_texts)" == "No plan bundles yet." ]] || fail

# 7. Help mentions /plan.
reset_fake
fixture "$(upd 70 42 private "/help")"
run_once
[[ "$(sent_texts)" == *"/plan [name]"* ]] || fail

echo "ok: squad-telegram /plan"