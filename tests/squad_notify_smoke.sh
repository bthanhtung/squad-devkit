#!/usr/bin/env bash
set -euo pipefail
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

# bash 3.2 (macOS) does not exit on a failed [[ ]] under set -e.
fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}" >&2
  exit 1
}

# The desktop branch under test is the macOS one (osascript).
[[ "$(uname -s)" == Darwin ]] || { echo "skip: osascript branch needs macOS"; exit 0; }

# Never touch a real terminal or notification backend from this test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL HERDR_PANE_ID HERDR_ENV TMUX TMUX_PANE \
  WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ ITERM_SESSION_ID TERM_PROGRAM \
  SQUAD_DEVKIT_ORCA_TERMINAL ORCA_TERMINAL_HANDLE ORCA_PANE_KEY HC_TERMINAL_ID \
  SQUAD_DEVKIT_NOTIFY SQUAD_DEVKIT_NOTIFY_BACKEND SQUAD_DEVKIT_NOTIFY_APP \
  SQUAD_DEVKIT_NOTIFY_BUNDLE_ID XDG_CONFIG_HOME XDG_DATA_HOME 2>/dev/null || true
export SQUAD_WORKER_PANES=0

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d "${TMPDIR:-/tmp}/squad-notify.XXXXXX")" || exit 1
temp_directory="$(cd "$temp_directory" && pwd -P)"
cleanup() { rm -rf "$temp_directory"; }
trap cleanup EXIT

export HOME="$temp_directory/home"
mkdir -p "$HOME" "$temp_directory/bin" "$temp_directory/ws"
export SQUAD_DEVKIT_WORKSPACE="$temp_directory/ws"
export SQUAD_DEVKIT_CONFIG="$temp_directory/config"
export SQUAD_DEVKIT_TELEGRAM_CONFIG="$temp_directory/telegram.env"
export SQUAD_DEVKIT_TELEGRAM_STATE="$temp_directory/telegram-state"

osascript_log="$temp_directory/osascript.log"
spool_log="$temp_directory/spool.log"
cat >"$temp_directory/bin/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$osascript_log"
EOF
chmod +x "$temp_directory/bin/osascript"
# Fail so the backend chain always reaches osascript, even on a host that has it.
printf '#!/usr/bin/env bash\nexit 1\n' >"$temp_directory/bin/terminal-notifier"
printf '#!/usr/bin/env bash\nexit 1\n' >"$temp_directory/bin/notify-send"
chmod +x "$temp_directory/bin/terminal-notifier" "$temp_directory/bin/notify-send"
export PATH="$temp_directory/bin:$PATH"

# Stub the phone copy so the test can see it still runs.
tg_spool_put() { printf '%s\n' "$*" >>"$spool_log"; }
# shellcheck source=../scripts/lib/squad-notify.sh
source "$repo_root/scripts/lib/squad-notify.sh"

reset_logs() { : >"$osascript_log"; : >"$spool_log"; }
expect_notification() { [[ -s "$osascript_log" ]] || fail; }
expect_silence() { [[ ! -s "$osascript_log" ]] || fail; }
expect_spool() { [[ -s "$spool_log" ]] || fail; }
expect_spool_once() { [[ "$(grep -c '' "$spool_log" || true)" -eq 1 ]] || fail; }

# No config: notification shown, phone copy sent.
reset_logs
squad_notify "title" "body"
expect_notification
expect_spool

# notify=0 in the config: no osascript call, phone copy still runs.
mkdir -p "$(dirname "$SQUAD_DEVKIT_CONFIG")"
printf 'notify=0\n' >"$SQUAD_DEVKIT_CONFIG"
reset_logs
squad_notify "title" "body"
expect_silence
expect_spool

# The env var wins over the config, in both directions.
reset_logs
(SQUAD_DEVKIT_NOTIFY=1 squad_notify "title" "body")
expect_notification
rm -f "$SQUAD_DEVKIT_CONFIG"
reset_logs
(SQUAD_DEVKIT_NOTIFY=0 squad_notify "title" "body")
expect_silence

# An empty env value counts as unset, so the config still applies.
printf 'notify=0\n' >"$SQUAD_DEVKIT_CONFIG"
reset_logs
(export SQUAD_DEVKIT_NOTIFY=''; squad_notify "title" "body")
expect_silence

# A line that only contains notify=0 as text does not disable anything.
printf '# notify=0\n' >"$SQUAD_DEVKIT_CONFIG"
reset_logs
squad_notify "title" "body"
expect_notification

# Garbage in the value is not notify=0, and nothing in the file runs.
sentinel="$temp_directory/executed"
printf 'notify=0; touch %s\n' "$sentinel" >"$SQUAD_DEVKIT_CONFIG"
reset_logs
squad_notify "title" "body"
expect_notification
[[ ! -e "$sentinel" ]] || { echo "config file was executed" >&2; fail; }

# Successful worker-done alerts skip Telegram; the desktop notification still runs.
rm -f "$SQUAD_DEVKIT_TELEGRAM_CONFIG"
reset_logs
squad_notify "worker" $'✅ Done (exit 0)\nmore detail'
expect_notification
[[ ! -s "$spool_log" ]] || fail

# Failures still go to Telegram.
reset_logs
squad_notify "worker" "❌ Failed (exit 1)"
expect_spool_once

# TELEGRAM_NOTIFY_WORKER_DONE=1 brings successful worker-done alerts back.
printf 'TELEGRAM_NOTIFY_WORKER_DONE=1\n' >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
reset_logs
squad_notify "worker" "✅ Done (exit 0)"
expect_notification
expect_spool_once

# The flag accepts export, quotes, and true/yes/on spellings.
printf 'export TELEGRAM_NOTIFY_WORKER_DONE="yes"\n' >"$SQUAD_DEVKIT_TELEGRAM_CONFIG"
reset_logs
squad_notify "worker" "✅ Done (exit 0)"
expect_spool_once

echo "squad_notify smoke: ok"