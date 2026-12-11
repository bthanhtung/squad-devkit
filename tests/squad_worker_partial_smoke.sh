#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
# Runs that exit 0 without being done: the report says it stopped early, the
# brief's verification failed, or no verification evidence was produced.
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}: $*" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d /tmp/squad-worker-partial.XXXXXX)"
unset TMUX TMUX_PANE SQUAD_PLAN SQUAD_DEVKIT_WORKSPACE SQUAD_WORKTREE_WORKSPACE \
  SQUAD_WORKER_WORKTREE SQUAD_MANAGER_ID SQUAD_WORKER_PARTIAL SQUAD_WORKER_NOTIFY \
  SQUAD_WORKER_BRIEF_VERIFY SQUAD_DEVKIT_FALLBACK_MANAGER
export HOME="$tmp/home" SQUAD_DEVKIT_NOTIFY=0 SQUAD_WORKER_PANES=0
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$tmp/bin" "$tmp/project"
export PATH="$repo_root/target/debug:$tmp/bin:$PATH"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# Stand-in non-streaming engine: the report goes to stdout.
cat >"$tmp/bin/grok" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_REPORT:-Done.}"
EOF
chmod +x "$tmp/bin/grok"

cd "$tmp/project"
squad init >/dev/null
squad join manager --role manager-devkit --client claude --protocol-version 2 >/dev/null
worker="$repo_root/scripts/squad-worker.sh"

# A report with evidence and a passing line stays completed, even though the
# brief has a Verification heading that declares no runnable command.
printf 'Task body.\n\n## Verification\nRun the suite.\n' >"$tmp/brief-done"
FAKE_REPORT='Done. ## Evidence all tests pass' \
  /bin/bash "$worker" p-done --engine grok --brief-file "$tmp/brief-done" >/dev/null
status="$(ls .squad/workers/p-done-*.status)"
grep -qx 'state=completed' "$status" || fail 'evidence report should complete'
grep -qx 'exit=0' "$status" || fail 'exit should be 0'
grep -qx 'reason=' "$status" || fail 'completed run should have no reason'
grep -qx 'brief_verify=0/0' "$status" || fail 'nothing runnable should record 0/0'
grep -q 'assigned_to: p-done' <<<"$(squad task list --status completed)" || fail 'task not completed'

# The engine's own report says it is not done: no task completion, partial.
printf 'Task body.\n' >"$tmp/brief"
FAKE_REPORT='Implementation incomplete. No verification ran.' \
  /bin/bash "$worker" p-report --engine grok --brief-file "$tmp/brief" >/dev/null
status="$(ls .squad/workers/p-report-*.status)"
grep -qx 'state=partial' "$status" || fail 'incomplete report should be partial'
grep -qx 'exit=0' "$status" || fail 'partial exit should stay 0'
grep -qx 'reason=report says incomplete' "$status" || fail 'partial reason wrong'
! grep -q 'assigned_to: p-report' <<<"$(squad task list --status completed)" || fail 'partial task was completed'
grep -q 'p-report (grok) finished task .* PARTIAL (report says incomplete)\.' \
  <<<"$(squad receive manager)" || fail 'partial completion message wrong'

# Auto-verification ran and failed: partial, with the counts in the reason.
printf 'Task body.\n\n## Verification\n```sh\ntrue\nfalse\n```\n' >"$tmp/brief-fail"
FAKE_REPORT='Done. All checks pass.' \
  /bin/bash "$worker" p-verify --engine grok --brief-file "$tmp/brief-fail" >/dev/null
status="$(ls .squad/workers/p-verify-*.status)"
grep -qx 'state=partial' "$status" || fail 'failed verification should be partial'
grep -qx 'brief_verify=1/2' "$status" || fail 'verification counts missing'
grep -qx 'reason=verification failed (1/2)' "$status" || fail 'verification reason wrong'
grep -q 'PARTIAL (verification failed (1/2))' <<<"$(squad receive manager)" || fail 'verify partial message wrong'

# A Verification heading with nothing runnable and a bare "Done." report is no
# verification evidence at all.
printf 'Task body.\n\n## Verification\nCheck it by hand.\n' >"$tmp/brief-bare"
FAKE_REPORT='Done.' \
  /bin/bash "$worker" p-bare --engine grok --brief-file "$tmp/brief-bare" >/dev/null
status="$(ls .squad/workers/p-bare-*.status)"
grep -qx 'state=partial' "$status" || fail 'bare report should be partial'
grep -qx 'brief_verify=0/0' "$status" || fail 'no command should be recorded'
grep -qx 'reason=no verification evidence' "$status" || fail 'evidence reason wrong'
grep -q 'PARTIAL (no verification evidence)' <<<"$(squad receive manager)" || fail 'evidence partial message wrong'

# SQUAD_WORKER_PARTIAL=0 restores the old always-completed behaviour.
FAKE_REPORT='Implementation incomplete.' \
  SQUAD_WORKER_PARTIAL=0 /bin/bash "$worker" p-off --engine grok --brief-file "$tmp/brief" >/dev/null
status="$(ls .squad/workers/p-off-*.status)"
grep -qx 'state=completed' "$status" || fail 'PARTIAL=0 should complete'
grep -q 'assigned_to: p-off' <<<"$(squad task list --status completed)" || fail 'task not completed with PARTIAL=0'

# The plan ledger records the partial status too.
"$repo_root/scripts/squad-devkit.sh" plan new demo 'Demo bundle' >/dev/null
cat >"$PWD/.squad/plans/demo/plan.md" <<'PLAN'
# Demo bundle

## Triage
- Risk: low
- Complexity: low
- squad-route: dev worker

## Goal
Ship the thing.

## Tasks
1. Do it.

## Acceptance
- It works.
PLAN
FAKE_REPORT='Implementation incomplete.' \
  /bin/bash "$worker" p-plan --engine grok --brief-file "$tmp/brief" --plan-bundle demo >/dev/null
bundle="$PWD/.squad/plans/demo"
brief_path=("$bundle"/briefs/p-plan-*.md)
run="${brief_path[0]##*/}"; run="${run%.md}"
grep -E '^- Status: partial \(exit 0\) · duration [0-9]+s · cost n/a$' "$bundle/evidence/$run.md" >/dev/null \
  || fail 'evidence status line wrong'
awk -F '\t' '$2=="p-plan" && $7=="partial" {found=1} END {exit !found}' "$bundle/ledger.tsv" \
  || fail 'partial ledger row missing'

echo 'squad_worker_partial_smoke: ok'
