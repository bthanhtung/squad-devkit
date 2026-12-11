#!/usr/bin/env bash
# Plan bundles end to end through squad-worker.sh: brief, sub-plan, evidence and
# ledger rows for completed, failed and stopped runs; nothing when unbundled.
# A stub engine stands in for every real one; nothing touches the network.
set -euo pipefail
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID SQUAD_MANAGER_ID SQUAD_PLAN_BUNDLE SQUAD_DEVKIT_WORKSPACE \
  SQUAD_WORKTREE_WORKSPACE SQUAD_WORKER_WORKTREE SQUAD_WORKER_VIEW SQUAD_DEVKIT_YOLO
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}: $*" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d /tmp/squad-worker-plan-bundle.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$tmp/bin" "$tmp/project"
export PATH="$repo_root/target/debug:$tmp/bin:$PATH"
export FAKE_PROMPT="$tmp/prompt"
cat >"$tmp/bin/grok" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$FAKE_PROMPT"
if [[ -n "${FAKE_FAIL:-}" ]]; then exit 3; fi
while (( $# )); do
  if [[ "$1" == --cwd ]]; then cd "$2"; shift; fi
  shift
done
if [[ -n "${FAKE_EDIT:-}" ]]; then echo changed > changed.txt; fi
printf 'Done.\n## Sub-plan\n- [x] Work\n## Evidence\n- checked\n'
EOF
chmod +x "$tmp/bin/grok"
cd "$tmp/project"
squad init >/dev/null
squad join manager --role manager-devkit --client claude --protocol-version 2 >/dev/null
worker="$repo_root/scripts/squad-worker.sh"
brief="$tmp/brief"
printf 'Brief with newline\n' >"$brief"
export PRIVATE_TEST_SECRET='secret-must-not-appear-in-evidence'

# A bundle holds plan.md plus the per-run folders.
"$repo_root/scripts/squad-devkit.sh" plan new demo 'Demo bundle' >/dev/null
bundle="$PWD/.squad/plans/demo"
cat >"$bundle/plan.md" <<'PLAN'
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

# --- completed run --------------------------------------------------------

/bin/bash "$worker" alpha --engine grok --brief-file "$brief" --plan-bundle demo --no-worktree >/dev/null
[[ "$(find "$bundle/briefs" -type f | wc -l | tr -d ' ')" == 1 ]] || fail 'brief not copied into the bundle'
brief_copy="$(find "$bundle/briefs" -type f -name 'alpha-*.md' | head -n 1)"
run="${brief_copy##*/}"
run="${run%.md}"
cmp "$brief" "$brief_copy" || fail 'bundle brief differs from the brief the run received'
subplan="$bundle/subplans/$run.md"
[[ -f "$subplan" ]] || fail 'sub-plan not written'
printf '## Sub-plan\n- [x] Work\n' >"$tmp/expected"
cmp "$tmp/expected" "$subplan" || fail 'sub-plan content wrong'
evidence="$bundle/evidence/$run.md"
grep -Fx "# Evidence $run" "$evidence" >/dev/null || fail 'evidence title wrong'
grep -E '^- Worker: alpha · grok · role dev · task ' "$evidence" >/dev/null || fail 'evidence worker line wrong'
grep -E '^- Status: completed \(exit 0\) · duration [0-9]+s · cost n/a$' "$evidence" >/dev/null || fail 'evidence status line wrong'
grep -Fx -- '- Worktree: none (in place)' "$evidence" >/dev/null || fail 'evidence worktree line wrong'
grep -Fx -- '- Changed files (0):' "$evidence" >/dev/null || fail 'evidence file count wrong'
grep -Fx '  none' "$evidence" >/dev/null || fail 'evidence missing no-change marker'
for line in '## Report' 'Done.' '## Evidence' '## Links'; do
  grep -Fx "$line" "$evidence" >/dev/null || fail "evidence missing line: $line"
done
for line in Log Report Status; do
  grep -E "^- $line: /" "$evidence" >/dev/null || fail "evidence missing $line link"
done
grep -F "$PRIVATE_TEST_SECRET" "$evidence" && fail 'secret leaked into evidence'
awk -F '\t' 'NR==1 {if ($1!="ts" || $10!="evidence" || NF!=10) exit 1}
  NR==2 {if ($2!="alpha" || $4!="grok" || $7!="completed" || $10!=file || NF!=10) exit 1}
  END {if (NR!=2) exit 1}' file="evidence/$run.md" "$bundle/ledger.tsv" \
  || fail 'completed ledger row wrong'
grep -F 'If you split this task into steps or sub-tasks' "$FAKE_PROMPT" >/dev/null \
  || fail 'bundle runs do not ask for a sub-plan'

# --- failed run -----------------------------------------------------------

if FAKE_FAIL=1 /bin/bash "$worker" bad --engine grok --brief fail --plan-bundle demo --no-worktree \
  >"$tmp/out" 2>"$tmp/err"; then
  fail 'failing run exited 0'
else
  status=$?
fi
[[ "$status" == 3 ]] || fail "failing run exit $status, want 3"
grep -F 'Status: failed (exit 3)' "$bundle"/evidence/bad-*.md >/dev/null || fail 'failed evidence missing'
awk -F '\t' '$2=="bad" && $7=="failed" {found=1} END {exit !found}' "$bundle/ledger.tsv" \
  || fail 'failed ledger row missing'

# --- nothing without a bundle --------------------------------------------

before="$(find .squad/plans -type f | wc -l | tr -d ' ')"
/bin/bash "$worker" plain --engine grok --brief plain --no-worktree >/dev/null
[[ "$(find .squad/plans -type f | wc -l | tr -d ' ')" == "$before" ]] || fail 'an unbundled run wrote into .squad/plans'
! grep -F 'If you split this task into steps or sub-tasks' "$FAKE_PROMPT" >/dev/null \
  || fail 'unbundled runs still ask for a sub-plan'

# --- validation -----------------------------------------------------------

if /bin/bash "$worker" invalid --engine grok --brief x --plan-bundle ../x >"$tmp/out" 2>"$tmp/err"; then
  fail 'bad bundle slug accepted'
else
  status=$?
fi
[[ "$status" == 2 ]] || fail "bad slug exit $status, want 2"
grep -Fx 'Invalid plan slug: ../x' "$tmp/err" >/dev/null || fail 'bad slug message wrong'

# A bundle without a complete plan.md is refused instead of silently running.
mkdir -p .squad/plans/empty
if /bin/bash "$worker" incomplete --engine grok --brief x --plan-bundle empty --no-worktree \
  >"$tmp/out" 2>"$tmp/err"; then
  fail 'bundle without a plan was accepted'
else
  status=$?
fi
[[ "$status" == 2 ]] || fail "incomplete plan exit $status, want 2"
grep -F 'plan' "$tmp/err" >/dev/null || fail 'incomplete plan message missing'

# --- current bundle -------------------------------------------------------
# Without --plan-bundle the worker follows the current bundle; --no-plan-bundle
# opts out. (The per-manager file name is covered by the plan bundle smoke test.)

printf 'demo\n' >.squad/plans/.current
before="$(find .squad/plans -type f | wc -l | tr -d ' ')"
/bin/bash "$worker" auto1 --engine grok --brief auto --no-worktree >/dev/null
[[ "$(find .squad/plans -type f | wc -l | tr -d ' ')" -gt "$before" ]] || fail 'current bundle not used'
awk -F '\t' '$2=="auto1" && $7=="completed" {found=1} END {exit !found}' "$bundle/ledger.tsv" \
  || fail 'current bundle ledger row missing'
before="$(find .squad/plans -type f | wc -l | tr -d ' ')"
/bin/bash "$worker" auto2 --engine grok --brief auto --no-worktree --no-plan-bundle >/dev/null
[[ "$(find .squad/plans -type f | wc -l | tr -d ' ')" == "$before" ]] || fail '--no-plan-bundle still wrote into the bundle'
rm -f .squad/plans/.current

# --- merge and discard rows ----------------------------------------------

git init -q
git config user.name Test
git config user.email test@example.invalid
echo base >base.txt
git add base.txt
git commit -qm base
FAKE_EDIT=1 /bin/bash "$worker" merger --engine grok --brief merge --plan-bundle demo --worktree >/dev/null
/bin/bash "$worker" --merge merger --plan-bundle demo >/dev/null
awk -F '\t' '$2=="merger" && $7=="merged" && $9==1 && $10=="-" {found=1} END {exit !found}' "$bundle/ledger.tsv" \
  || fail 'merged ledger row wrong'
SQUAD_PLAN_BUNDLE=demo /bin/bash "$worker" discard --engine grok --brief discard --worktree >/dev/null
SQUAD_PLAN_BUNDLE=demo /bin/bash "$worker" --discard discard >/dev/null
awk -F '\t' '$2=="discard" && $7=="discarded" && $10=="-" {found=1} END {exit !found}' "$bundle/ledger.tsv" \
  || fail 'discarded ledger row wrong'

# Two concurrent ledger writers must never interleave inside a row.
sed -n '/^plan_ledger() {/,/^}/p' "$worker" >"$tmp/ledger_fn.sh"
[[ -s "$tmp/ledger_fn.sh" ]] || fail 'plan_ledger not found'
cat >"$tmp/race_writer.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
workspace_root="$1"
plan_slug="$2"
worker="$3"
EOF
cat "$tmp/ledger_fn.sh" >>"$tmp/race_writer.sh"
cat >>"$tmp/race_writer.sh" <<'EOF'
i=0
while (( i < 200 )); do
  plan_ledger "2026-01-01T00:00:00Z" "$worker" "run-$i" engine model dev completed 0.1 1 evidence/x.md
  i=$((i + 1))
done
EOF
/bin/bash "$tmp/race_writer.sh" "$PWD" race w1 &
race_pid1=$!
/bin/bash "$tmp/race_writer.sh" "$PWD" race w2 &
race_pid2=$!
wait "$race_pid1"
wait "$race_pid2"
race_ledger=".squad/plans/race/ledger.tsv"
[[ "$(wc -l <"$race_ledger" | tr -d ' ')" == 401 ]] || fail 'concurrent ledger writes lost or merged rows'
awk -F '\t' 'NR==1 && $1!="ts" {exit 1} NF!=10 {exit 1}' "$race_ledger" || fail 'concurrent ledger rows malformed'

# TERM before the engine finishes must still record evidence and a ledger row.
mkdir -p .squad/plans/stopdemo
cp "$bundle/plan.md" .squad/plans/stopdemo/plan.md
mkdir -p "$tmp/slowbin"
cat >"$tmp/slowbin/grok" <<'EOF'
#!/usr/bin/env bash
sleep 30
EOF
chmod +x "$tmp/slowbin/grok"
PATH="$tmp/slowbin:$PATH" /bin/bash "$worker" stopped --engine grok --brief-file "$brief" \
  --plan-bundle stopdemo --no-worktree >"$tmp/stop.out" 2>"$tmp/stop.err" &
stop_pid=$!
for _ in $(seq 1 200); do
  [[ -n "$(ls -A .squad/plans/stopdemo/briefs 2>/dev/null)" ]] && break
  sleep 0.05
done
kill -TERM "$stop_pid" 2>/dev/null || true
if wait "$stop_pid"; then stop_status=0; else stop_status=$?; fi
[[ "$stop_status" -ne 0 ]] || fail 'stopped run exited 0'
stop_ledger=".squad/plans/stopdemo/ledger.tsv"
awk -F '\t' 'NR>1 && ($7=="stopped" || $7=="failed") && NF==10 {found=1} END {exit !found}' "$stop_ledger" \
  || fail 'stopped run left no ledger row'
[[ "$(find .squad/plans/stopdemo/evidence -type f -name '*.md' | wc -l | tr -d ' ')" == 1 ]] \
  || fail 'stopped run left no single evidence file'

echo 'squad worker plan bundle smoke: ok'