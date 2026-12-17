#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
# Name the failing command, so CI logs show where a test stopped.
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

# bash 3.2 (macOS) does not exit on a failed [[ ]] under set -e.
fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d /tmp/squad-worker-notify-test.XXXXXX)"
cleanup() {
  rm -rf "$temp_directory"
}
trap cleanup EXIT

project_directory="$temp_directory/project"
test_bin="$temp_directory/bin"
mkdir -p "$project_directory" "$test_bin" "$temp_directory/home"
git init -q "$project_directory"
# Keep the real CLI as the fallback for everything that is not `send`.
REAL_SQUAD="$(command -v squad)"
export REAL_SQUAD
export NOTIFY_SEND_LOG="$temp_directory/sends"
: >"$NOTIFY_SEND_LOG"

cat >"$test_bin/squad" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == send ]]; then
  printf '%s\n' "${*//$'\n'/\\n}" >>"$NOTIFY_SEND_LOG"
  exit 0
fi
exec "$REAL_SQUAD" "$@"
EOF

# Stand-in engine: success prints a report, FAKE_GROK_FAIL exits non-zero with
# no report so squad-worker takes its failure path.
cat >"$test_bin/grok" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_GROK_FAIL:-}" ]]; then
  echo 'model error' >&2
  exit 3
fi
echo "${FAKE_GROK_REPORT:-Done. Files: none. Verification: ok.}"
EOF

# Manager CLI stand-in: prints the notification mode the launcher exported.
cat >"$test_bin/claude" <<'EOF'
#!/usr/bin/env bash
printf 'notify=%s\n' "${SQUAD_WORKER_NOTIFY:-unset}"
if [[ "${FAKE_CLAUDE_HANDOFF:-0}" == 1 && -n "${SQUAD_MANAGER_ID:-}" ]]; then
  mkdir -p .squad/managers
  printf '{"error":"rate_limit"}\n' >".squad/managers/${SQUAD_MANAGER_ID}.handoff.json"
fi
EOF
cat >"$test_bin/opencode" <<'EOF'
#!/usr/bin/env bash
printf 'notify=%s\n' "${SQUAD_WORKER_NOTIFY:-unset}"
EOF
chmod +x "$test_bin"/*

export HOME="$temp_directory/home"
export XDG_CONFIG_HOME="$HOME/.config"
export SQUAD_DEVKIT_NOTIFY=0
export PATH="$test_bin:$PATH"
unset SQUAD_WORKER_NOTIFY SQUAD_DEVKIT_WORKSPACE SQUAD_MANAGER_ID TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID ZELLIJ DISPLAY WAYLAND_DISPLAY \
  SQUAD_WORKER_BRIEF_LINT SQUAD_WORKER_PARTIAL

cd "$project_directory"
squad init >/dev/null
cp "$repo_root/templates/devkit/dev.md" .squad/roles/dev.md
# `squad send --task-id` needs a manager agent in the same workspace.
squad join manager --role manager --client claude --protocol-version 2 >/dev/null
worker="$repo_root/scripts/squad-worker.sh"
brief='Fix add() in calc.py
Files you own: calc.py'

sends() { wc -l <"$NOTIFY_SEND_LOG" | tr -d ' '; }
# Task ids and run names are per-run; the text around them must not change.
normalize() {
  sed -E -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/TASK/g' \
    -e 's/dev-n[0-9]+-[0-9]{8}-[0-9]{6}/RUN/g' "$1"
}

# Default: one `squad send` for a completed run.
printf '%s\n' "$brief" | "$worker" dev-n1 --engine grok --brief-file - --no-worktree \
  >"$temp_directory/out-default" 2>"$temp_directory/err-default"
[[ "$(sends)" == 1 ]] || fail
grep -q 'dev-n1 (grok) completed task ' "$NOTIFY_SEND_LOG"

# SQUAD_WORKER_NOTIFY=exit: same stdout, no send.
sleep 1
printf '%s\n' "$brief" | env SQUAD_WORKER_NOTIFY=exit "$worker" dev-n1 --engine grok --brief-file - --no-worktree \
  >"$temp_directory/out-exit" 2>"$temp_directory/err-exit"
[[ "$(sends)" == 1 ]] || fail
cmp -s <(normalize "$temp_directory/out-default") <(normalize "$temp_directory/out-exit") || fail
cmp -s "$temp_directory/err-default" "$temp_directory/err-exit" || fail

# Default: one `squad send` for a failed run.
status=0
printf '%s\n' "$brief" | FAKE_GROK_FAIL=1 "$worker" dev-n2 --engine grok --brief-file - --no-worktree \
  >"$temp_directory/out-fail-default" 2>"$temp_directory/err-fail-default" || status=$?
(( status != 0 )) || fail
[[ "$(sends)" == 2 ]] || fail
grep -q 'dev-n2 (grok) failed on task ' "$NOTIFY_SEND_LOG"

# SQUAD_WORKER_NOTIFY=exit: same failure output (run names normalized), no send.
sleep 1
status=0
printf '%s\n' "$brief" | SQUAD_WORKER_NOTIFY=exit FAKE_GROK_FAIL=1 "$worker" dev-n2 --engine grok --brief-file - --no-worktree \
  >"$temp_directory/out-fail-exit" 2>"$temp_directory/err-fail-exit" || status=$?
(( status != 0 )) || fail
[[ "$(sends)" == 2 ]] || fail
cmp -s <(normalize "$temp_directory/out-fail-default") <(normalize "$temp_directory/out-fail-exit") || fail
cmp -s <(normalize "$temp_directory/err-fail-default") <(normalize "$temp_directory/err-fail-exit") || fail

# The launcher exports SQUAD_WORKER_NOTIFY=exit for Claude Code only.
launcher="$repo_root/scripts/lib/squad-devkit-manager.sh"
claude_output="$(cd "$project_directory" && "$launcher" claude 'You are the manager.' 2>"$temp_directory/manager-claude.err")"
[[ "$claude_output" == *'notify=exit'* ]] || fail
opencode_output="$(cd "$project_directory" && "$launcher" opencode 'You are the manager.' 2>"$temp_directory/manager-opencode.err")"
[[ "$opencode_output" == *'notify=unset'* ]] || fail

# Fallback handoff from Claude must unset SQUAD_WORKER_NOTIFY so fallback workers still notify.
handoff_output="$(cd "$project_directory" && FAKE_CLAUDE_HANDOFF=1 SQUAD_DEVKIT_FALLBACK_MANAGER=opencode "$launcher" claude 'You are the manager.' 2>"$temp_directory/manager-handoff.err")"
[[ "$handoff_output" == *'notify=exit'* ]] || fail
[[ "$handoff_output" == *'notify=unset'* ]] || fail
grep -q 'SQUAD_WORKER_NOTIFY=exit' "$temp_directory/manager-handoff.err" || true
grep -q 'squad-worker --list' "$repo_root/scripts/lib/squad-devkit-manager.sh" || fail

echo "squad_worker_notify_smoke: ok"
