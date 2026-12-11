#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0 SQUAD_WORKER_DETACHED=1
# Name the failing command, so CI logs show where a test stopped.
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}: $*" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d "${TMPDIR:-/tmp}/squad-worker-stats.XXXXXX")"
cleanup() {
  rm -rf "$temp_directory"
}
trap cleanup EXIT
unset SQUAD_DEVKIT_WORKSPACE SQUAD_DEVKIT_PROJECT_ROOT SQUAD_MANAGER_ID SQUAD_PLAN SQUAD_PLAN_BUNDLE
export HOME="$temp_directory/home"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$temp_directory/bin"
worker="$repo_root/scripts/squad-worker.sh"
devkit="$repo_root/scripts/squad-devkit.sh"

workspace="$temp_directory/workspace"
workers="$workspace/.squad/workers"
mkdir -p "$workers"

now="$(date +%s)"
# One status file per run, fields as squad-worker writes them.
write_status() {
  local file="$1" engine="$2" model="$3" state="$4" reason="$5" cost_status="$6"
  local cost="$7" started="$8" finished="$9"
  cat >"$file" <<EOF
worker=w
engine=$engine
model=$model
model_tier=balanced
attempt=1
state=$state
reason=$reason
cost_usd=$cost
cost_status=$cost_status
started=$started
finished=$finished
EOF
}

write_status "$workers/a-1.status" claude claude-sonnet completed "" reported 0.10 "$(( now - 7200 ))" "$(( now - 7080 ))"
write_status "$workers/a-2.status" claude claude-sonnet completed "" reported 0.20 "$(( now - 3600 ))" "$(( now - 3480 ))"
write_status "$workers/a-3.status" claude claude-sonnet partial "report says incomplete" estimated 0.05 "$(( now - 1800 ))" "$(( now - 1740 ))"
write_status "$workers/a-4.status" claude claude-sonnet failed "timed out after 45m" reported 0.01 "$(( now - 600 ))" "$(( now - 540 ))"
write_status "$workers/a-5.status" claude claude-sonnet failed "timed out after 5m" reported 0.02 "$(( now - 864000 ))" "$(( now - 863940 ))"
write_status "$workers/b-1.status" codex gpt-5 completed "" reported 0.30 "$(( now - 1800 ))" "$(( now - 1740 ))"
write_status "$workers/b-2.status" codex gpt-5 stopped "stopped by request" unknown "" "$(( now - 900 ))" "$(( now - 840 ))"
write_status "$workers/c-1.status" opencode qwen completed "" unknown "" "$(( now - 3600 ))" "$(( now - 3600 ))"

assert_row() {
  local output="$1" label="$2" pattern="$3"
  grep -Eq "^${label} +${pattern}\$" <<<"$output" || fail "row for $label does not match: $(grep -F "$label" <<<"$output")"
}

echo "=== Test 1: per engine/model outcomes and top failure reasons ==="
output="$(SQUAD_DEVKIT_WORKSPACE="$workspace" "$worker" --stats)"
grep -Eq '^Engine/model +Runs +Completed +Partial +Failed +Stopped +Success% +Cost +Median min$' <<<"$output" ||
  fail "table header: $output"
assert_row "$output" claude/claude-sonnet '5 +2 +1 +2 +0 +40% +\$0\.38 +1\.0'
assert_row "$output" codex/gpt-5 '2 +1 +0 +0 +1 +50% +\$0\.30 \(\+1 unknown\) +1\.0'
assert_row "$output" opencode/qwen '1 +1 +0 +0 +0 +100% +unknown +0\.0'
first_row="$(awk 'NR > 2 && NF { print $1; exit }' <<<"$output")"
[[ "$first_row" == claude/claude-sonnet ]] || fail "rows are not sorted by runs desc: $first_row"
reasons="$(awk '/^Top failure reasons:/{found=1; next} found' <<<"$output")"
[[ "$(sed -n '1p' <<<"$reasons")" =~ ^[[:space:]]+2[[:space:]]+timed\ out\ after\ Nm$ ]] || fail "first reason: $(sed -n '1p' <<<"$reasons")"
[[ "$(sed -n '2p' <<<"$reasons")" =~ ^[[:space:]]+1[[:space:]]+stopped\ by\ request$ ]] || fail "second reason: $(sed -n '2p' <<<"$reasons")"
[[ -z "$(sed -n '3p' <<<"$reasons")" ]] || fail "unexpected extra reason: $(sed -n '3p' <<<"$reasons")"
echo "PASS: Test 1"

echo "=== Test 2: --since drops runs older than the window ==="
output="$(SQUAD_DEVKIT_WORKSPACE="$workspace" "$worker" --stats --since 1)"
assert_row "$output" claude/claude-sonnet '4 +2 +1 +1 +0 +50% +\$0\.36 +1\.5'
assert_row "$output" codex/gpt-5 '2 +1 +0 +0 +1 +50% +\$0\.30 \(\+1 unknown\) +1\.0'
reasons="$(awk '/^Top failure reasons:/{found=1; next} found' <<<"$output")"
[[ "$(sed -n '1p' <<<"$reasons")" =~ ^[[:space:]]+1[[:space:]]+stopped\ by\ request$ ]] || fail "first reason: $(sed -n '1p' <<<"$reasons")"
[[ "$(sed -n '2p' <<<"$reasons")" =~ ^[[:space:]]+1[[:space:]]+timed\ out\ after\ Nm$ ]] || fail "second reason: $(sed -n '2p' <<<"$reasons")"
echo "PASS: Test 2"

echo "=== Test 3: empty workspace and an empty window ==="
empty_workspace="$temp_directory/empty"
mkdir -p "$empty_workspace/.squad/workers"
output="$(SQUAD_DEVKIT_WORKSPACE="$empty_workspace" "$worker" --stats)"
[[ "$output" == "No worker runs found." ]] || fail "empty output: $output"
output="$(SQUAD_DEVKIT_WORKSPACE="$workspace" "$worker" --stats --since 0)"
[[ "$output" == "No finished worker runs found." ]] || fail "empty window output: $output"
echo "PASS: Test 3"

echo "=== Test 4: --since validation and usage ==="
set +e
status=0
SQUAD_DEVKIT_WORKSPACE="$workspace" "$worker" --stats --since soon >/dev/null 2>&1 || status=$?
set -e
[[ "$status" == 2 ]] || fail "--since soon exited $status, expected 2"
set +e
status=0
"$worker" --list --since 1 >/dev/null 2>&1 || status=$?
set -e
[[ "$status" == 2 ]] || fail "--since without --stats exited $status, expected 2"
"$worker" --help | grep -Fq -- '--stats [--since DAYS]' || fail 'usage is missing --stats'
echo "PASS: Test 4"

echo "=== Test 5: squad-devkit --stats keeps its engine/tier table and adds the section ==="
output="$(SQUAD_DEVKIT_PROJECT_ROOT="$workspace" "$devkit" --stats)"
grep -q '^ENGINE   TIER' <<<"$output" || fail "engine/tier table is missing: $output"
assert_row "$output" claude/claude-sonnet '5 +2 +1 +2 +0 +40% +\$0\.38 +1\.0'
output="$(SQUAD_DEVKIT_PROJECT_ROOT="$workspace" "$devkit" --stats --since 1)"
assert_row "$output" claude/claude-sonnet '4 +2 +1 +1 +0 +50% +\$0\.36 +1\.5'
echo "PASS: Test 5"

echo "All squad-worker --stats tests passed."