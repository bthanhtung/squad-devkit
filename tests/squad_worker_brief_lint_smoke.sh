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
temp_directory="$(mktemp -d /tmp/squad-brief-lint-test.XXXXXX)"
cleanup() {
  rm -rf "$temp_directory"
}
trap cleanup EXIT
unset SQUAD_WORKER_BRIEF_LINT SQUAD_DEVKIT_WORKSPACE SQUAD_WORKER_WORKTREE SQUAD_MANAGER_ID
export HOME="$temp_directory/home"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME"

source "$repo_root/scripts/lib/squad-worker-brief-lint.sh"
worker="$repo_root/scripts/squad-worker.sh"
test_bin="$temp_directory/bin"
mkdir -p "$test_bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$test_bin/grok"
chmod +x "$test_bin/grok"
export PATH="$test_bin:$PATH"

full_brief='# Task
## Goal
Do the thing.
## Files you own
scripts/thing.sh
## Acceptance
It works.
## Verification
/bin/bash tests/thing_smoke.sh
'

# A complete dev brief passes silently, and the check always exits 0.
output="$(squad_brief_lint dev "$full_brief")" || fail
[[ -z "$output" ]] || fail
squad_brief_lint dev "Do the thing." >/dev/null || fail

# A dev brief missing Verification names it and nothing else.
output="$(squad_brief_lint dev 'Goal: x
Files you own: a.sh
Acceptance: ok
')" || fail
[[ "$output" == 'Verification' ]] || fail

# Missing sections come out in order, one per line.
output="$(squad_brief_lint dev 'Goal: x
')" || fail
[[ "$output" == $'Files you own\nAcceptance\nVerification' ]] || fail

# Aliases and case variations for the sections.
[[ -z "$(squad_brief_lint dev 'Files: a.sh
### ACCEPTANCE
Verification: run it')" ]] || fail
[[ -z "$(squad_brief_lint dev 'Owned files: a.sh
**Acceptance**
**Verification**')" ]] || fail

# Read-only roles do not own files and report instead of verifying.
[[ -z "$(squad_brief_lint reviewer 'Acceptance: findings reviewed')" ]] || fail
[[ -z "$(squad_brief_lint qa-po 'Acceptance: findings reviewed')" ]] || fail
[[ -z "$(squad_brief_lint researcher '# Report
What I found.')" ]] || fail
[[ -z "$(squad_brief_lint docs 'Acceptance: docs updated')" ]] || fail
[[ "$(squad_brief_lint reviewer 'Just look at it.')" == 'Acceptance' ]] || fail
[[ "$(squad_brief_lint qa-po 'Just look at it.')" == 'Acceptance' ]] || fail
[[ "$(squad_brief_lint researcher 'Just look at it.')" == 'Acceptance' ]] || fail
[[ "$(squad_brief_lint docs 'Just look at it.')" == 'Acceptance' ]] || fail

# Fix rounds reference the original brief, so they are skipped.
[[ -z "$(squad_brief_lint dev 'Fix round 2: apply the review notes.')" ]] || fail
[[ -z "$(squad_brief_lint reviewer 'Continue round: keep going.')" ]] || fail
[[ -z "$(squad_brief_lint dev 'Fix: the tests were red.')" ]] || fail
# Only the first five lines count.
[[ "$(squad_brief_lint dev 'one
two
three
four
five
Fix round 2')" == $'Files you own\nAcceptance\nVerification' ]] || fail

mkdir -p "$temp_directory/strict" "$temp_directory/warn" "$temp_directory/off" \
  "$temp_directory/workspace/.squad"
export SQUAD_DEVKIT_WORKSPACE="$temp_directory/workspace"

# strict: refuse before creating a worktree, a task, or worker state.
status=0
(
  cd "$temp_directory/strict"
  SQUAD_WORKER_BRIEF_LINT=strict "$worker" strict-1 --engine grok --brief 'Do a thing.' \
    >/dev/null 2>"$temp_directory/strict.err"
) || status=$?
[[ "$status" == 2 ]] || fail
grep -qx 'Brief lint: missing Files you own, Acceptance, Verification' "$temp_directory/strict.err"
[[ ! -e "$temp_directory/strict/.squad" ]] || fail

# warn: print the warning and keep going (the next check fails on its own).
status=0
(
  cd "$temp_directory/warn"
  SQUAD_WORKER_BRIEF_LINT=warn "$worker" warn-1 --engine grok --worktree --brief 'Do a thing.' \
    >/dev/null 2>"$temp_directory/warn.err"
) || status=$?
[[ "$status" == 2 ]] || fail
grep -qx 'Brief lint: missing Files you own, Acceptance, Verification' "$temp_directory/warn.err"
grep -q -- '--worktree needs a git repository' "$temp_directory/warn.err"
[[ ! -e "$temp_directory/workspace/.squad/workers" ]] || fail

# off: no lint at all.
status=0
(
  cd "$temp_directory/off"
  SQUAD_WORKER_BRIEF_LINT=off "$worker" off-1 --engine grok --worktree --brief 'Do a thing.' \
    >/dev/null 2>"$temp_directory/off.err"
) || status=$?
[[ "$status" == 2 ]] || fail
! grep -q 'Brief lint' "$temp_directory/off.err" || fail
grep -q -- '--worktree needs a git repository' "$temp_directory/off.err"

echo 'squad_worker_brief_lint_smoke: ok'
