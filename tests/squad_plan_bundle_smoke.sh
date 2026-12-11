#!/usr/bin/env bash
# Smoke test for `squad-devkit plan`: bundles, status, current bundle, handoff
# and tidy. Everything is local; nothing touches a terminal or the network.
set -euo pipefail
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID SQUAD_MANAGER_ID SQUAD_PLAN_BUNDLE
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/squad-plan-bundle.XXXXXX")" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

export SQUAD_DEVKIT_WORKSPACE="$tmp"
mkdir -p "$tmp/.squad/plans"
cli="$root/scripts/squad-devkit.sh"
plan="$tmp/.squad/plans/demo"

# --- plan new / validation ------------------------------------------------

if "$cli" plan new 'BAD slug' 2>/dev/null; then
  fail 'bad slug was accepted'
else
  [[ $? == 2 ]] || fail 'bad slug did not exit 2'
fi

"$cli" plan new demo 'Demo plan' >"$tmp/new.out"
[[ -f "$plan/plan.md" ]] || fail 'plan.md not created'
grep -q '^# Demo plan' "$plan/plan.md" || fail 'title missing from plan.md'
for heading in Triage Goal Findings Decisions Tasks Acceptance 'Open questions'; do
  grep -q "^## $heading$" "$plan/plan.md" || fail "heading $heading missing"
done
grep -qF "$plan/plan.md" "$tmp/new.out" || fail 'new did not print the plan path'
if "$cli" plan new demo 2>/dev/null; then
  fail 'plan new overwrote an existing plan'
fi

# --- fake bundle: w1 completed then merged, w2 failed, w3 completed ------

mkdir -p "$plan/subplans" "$plan/evidence"
printf '# Demo plan\n\n## Goal\nShip the thing.\n\n## Acceptance\n- works\n' >"$plan/plan.md"
{
  printf 'ts\tworker\trun\tengine\tmodel\trole\tstatus\tcost\tfiles\tevidence\n'
  printf '2026-01-01T00:00:00Z\tw1\tr1\tclaude\tsonnet\tworker\tcompleted\t$0.75\tfiles/a\tevidence/r1.md\n'
  printf '2026-01-01T01:00:00Z\tw1\tr1-merge\tclaude\tsonnet\tworker\tmerged\t$0.00\tfiles/a\t-\n'
  printf '2026-01-01T02:00:00Z\tw2\tr2\tcodex\tgpt-5\tworker\tfailed\t$0.50\tfiles/b\tevidence/r2.md\n'
  printf '2026-01-01T03:00:00Z\tw3\tr3\tclaude\topus\tworker\tcompleted\t$1.25\tfiles/c\tevidence/r3.md\n'
  printf '2026-01-01T04:00:00Z\tw4\tr4\tcodex\tgpt-5\tworker\tcompleted\t$0.25\tfiles/d\tevidence/r4.md\n'
  printf '2026-01-01T05:00:00Z\tw4\tr4-merge\tcodex\tgpt-5\tworker\tmerged-conflicts\t$0.00\tfiles/d\t-\n'
  printf '2026-01-01T06:00:00Z\tw6\tr6\tclaude\tsonnet\tworker\tcompleted\t$0.10\t0\tevidence/r6.md\n'
  printf '2026-01-01T07:00:00Z\tw7\tr7\tccr\t\tworker\tcompleted\t$0.30\t0\t-\n'
  printf '2026-01-01T08:00:00Z\tw5\tr5-merge\tcodex\tgpt-5\tworker\tdiscarded\t$0.00\tfiles/e\t-\n'
} >"$plan/ledger.tsv"

printf 'Sub-plan r1: split the parser.\n' >"$plan/subplans/r1.md"
printf 'Sub-plan r3: write the docs.\n' >"$plan/subplans/r3.md"
printf '# Evidence r1\n- Worker: w1\n- Status: completed (exit 0) · duration 12s · cost $0.75\n- API_KEY=sk-live-abcdef123456\n- Authorization: Bearer abcdefghijklmnop\n- Authorization: Basic dXNlcjpwYXNzd29yZA==\n- AIzaSyA1234567890abcdefghijklmnopqrstu\n- sk-ant-api03-AAAAAAAAAAAAAAAAAAAA\n- AKIAABCDEFGHIJKLMNOP\n- eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk\n- postgres://app:S3cretPass@db\n- -----BEGIN RSA PRIVATE KEY-----\n  MIIBOgIBAAJBAKfakefakefakefakefakefakefakefake\n  -----END RSA PRIVATE KEY-----\n- Worktree: /tmp/worktrees/w1\n- Patch: /tmp/patches/r1.patch\n## Links\n- /tmp/local/brief.md\n' >"$plan/evidence/r1.md"
printf '# Evidence r2\n- Worker: w2\n- Status: failed (exit 1)\n' >"$plan/evidence/r2.md"
printf '# Evidence r3\n- Worker: w3\n- Status: completed (exit 0)\n' >"$plan/evidence/r3.md"
printf '# Evidence r4\n- Worker: w4\n- Status: completed (exit 0)\n' >"$plan/evidence/r4.md"
printf '# Evidence r6\n- Worker: w6\n- Status: completed (exit 0)\n' >"$plan/evidence/r6.md"

# --- status ---------------------------------------------------------------

"$cli" plan status demo >"$tmp/status.out"
INDEX="$plan/INDEX.md"
[[ -f "$INDEX" ]] || fail 'INDEX.md not written'
grep -qF '| w1 | r1 | claude/sonnet | completed | $0.75 | files/a | merged | evidence/r1.md |' "$INDEX" \
  || fail 'w1 row wrong'
grep -qF '| w2 | r2 | codex/gpt-5 | failed | $0.50 | files/b | pending | evidence/r2.md |' "$INDEX" \
  || fail 'w2 row wrong'
grep -qF '| w3 | r3 | claude/opus | completed | $1.25 | files/c | pending | evidence/r3.md |' "$INDEX" \
  || fail 'w3 row wrong'
grep -qF '| w4 | r4 | codex/gpt-5 | completed | $0.25 | files/d | merged-conflicts | evidence/r4.md |' "$INDEX" \
  || fail 'w4 row wrong'
grep -qF '| w5 | - | -/- | - | - | - | discarded | - |' "$INDEX" \
  || fail 'orphan merge row (w5) dropped'
grep -qF '| w6 | r6 | claude/sonnet | completed | $0.10 | 0 | - | evidence/r6.md |' "$INDEX" \
  || fail 'read-only worker w6 row wrong'
grep -qF '| w7 | r7 | ccr | completed | $0.30 | 0 | - | - |' "$INDEX" \
  || fail 'ccr engine column wrong'
grep -qF 'w6' <(grep 'Failed/not merged:' "$INDEX") && fail 'read-only worker w6 listed as failed'
grep -qF 'w7' <(grep 'Failed/not merged:' "$INDEX") && fail 'read-only worker w7 listed as failed'
grep -qF 'Runs: 6' "$INDEX" || fail 'runs total wrong'
grep -qF 'Cost: $3.15' "$INDEX" || fail 'cost total wrong'
grep -qF 'Failed/not merged: w2, w3, w4' "$INDEX" || fail 'failed list wrong'
grep -qF 'Failed/not merged: w2, w3, w4' "$tmp/status.out" || fail 'stdout failed list wrong'
grep -qF 'w5' <(grep 'Failed/not merged:' "$INDEX") && fail 'orphan discarded worker w5 listed as failed'
grep -qF 'Cost: $3.15' "$tmp/status.out" || fail 'stdout cost wrong'
grep -qF 'w1' <(grep 'Failed/not merged:' "$INDEX") && fail 'merged worker w1 listed as failed'
grep -qF -- '- r1.md' "$INDEX" || fail 'sub-plans missing from index'

# --- current bundle -------------------------------------------------------

[[ "$("$cli" plan current)" == '(none)' ]] || fail 'current not (none) before use'
if "$cli" plan use nosuch 2>/dev/null; then
  fail 'use accepted a missing bundle'
else
  [[ $? == 2 ]] || fail 'use of a missing bundle did not exit 2'
fi
"$cli" plan use demo
[[ "$(cat "$tmp/.squad/plans/.current")" == demo ]] || fail 'use did not write .current'
[[ "$("$cli" plan current)" == demo ]] || fail 'current did not print the slug'
"$cli" plan new other >/dev/null
[[ "$("$cli" plan current)" == demo ]] || fail 'plan new changed current'
"$cli" plan status >"$tmp/status_current.out"
cmp "$tmp/status.out" "$tmp/status_current.out" || fail 'status without slug ignored current'
"$cli" plan handoff >"$tmp/handoff_current.out"
grep -qF '# Squad handoff: Demo plan' "$plan/handoff.md" || fail 'handoff without slug ignored current'
"$cli" plan use --clear
[[ ! -e "$tmp/.squad/plans/.current" ]] || fail 'use --clear did not remove .current'
[[ "$("$cli" plan current)" == '(none)' ]] || fail 'current not (none) after clear'
if "$cli" plan status 2>"$tmp/status_none.err" >/dev/null; then
  fail 'status without any plan did not fail'
else
  [[ $? == 2 ]] || fail 'status without any plan did not exit 2'
fi
grep -qxF 'No plan given and no current plan' "$tmp/status_none.err" \
  || fail 'no-current message missing'
if "$cli" plan handoff 2>/dev/null >/dev/null; then
  fail 'handoff without any plan did not fail'
else
  [[ $? == 2 ]] || fail 'handoff without any plan did not exit 2'
fi

# --- per-manager current bundle ------------------------------------------

# Each manager keeps its own .current-<SQUAD_MANAGER_ID>.
SQUAD_MANAGER_ID=m1 "$cli" plan use demo
SQUAD_MANAGER_ID=m2 "$cli" plan use other
[[ -f "$tmp/.squad/plans/.current-m1" ]] || fail 'm1 did not get .current-m1'
[[ "$(cat "$tmp/.squad/plans/.current-m2")" == other ]] || fail '.current-m2 wrong'
[[ "$(SQUAD_MANAGER_ID=m1 "$cli" plan current)" == demo ]] || fail 'm1 current wrong'
[[ "$(SQUAD_MANAGER_ID=m2 "$cli" plan current)" == other ]] || fail 'm2 current wrong'
SQUAD_MANAGER_ID=m2 "$cli" plan status >"$tmp/status_m2.out"
grep -qF 'Plan status: other' "$tmp/status_m2.out" || fail 'm2 status without slug ignored its current plan'
SQUAD_MANAGER_ID=m1 "$cli" plan use --clear
[[ ! -e "$tmp/.squad/plans/.current-m1" && -f "$tmp/.squad/plans/.current-m2" ]] \
  || fail 'clear touched another manager'
# Unset or unsafe id falls back to the shared .current.
SQUAD_MANAGER_ID='bad/id' "$cli" plan use demo
[[ "$(cat "$tmp/.squad/plans/.current")" == demo ]] || fail 'invalid id did not fall back to .current'
[[ "$(SQUAD_MANAGER_ID='bad/id' "$cli" plan current)" == demo ]] || fail 'invalid id current wrong'
rm -f "$tmp/.squad/plans/.current"

# The worker resolves the same file: drive its apply_current_plan directly.
worker="$root/scripts/squad-worker.sh"
sed -n '/^apply_current_plan() {/,/^}/p' "$worker" >"$tmp/apply_current_plan.sh"
grep -q '^apply_current_plan() {' "$tmp/apply_current_plan.sh" || fail 'apply_current_plan not found'
cat >"$tmp/current_driver.sh" <<'DRIVER'
#!/usr/bin/env bash
set -euo pipefail
source "$1/scripts/lib/squad-plan.sh"
workspace_root="$2"
plan_slug=''
plan_bundle_disabled=0
DRIVER
cat "$tmp/apply_current_plan.sh" >>"$tmp/current_driver.sh"
printf 'apply_current_plan\nprintf "%%s\\n" "${plan_slug:-none}"\n' >>"$tmp/current_driver.sh"
[[ "$(SQUAD_MANAGER_ID=m2 /bin/bash "$tmp/current_driver.sh" "$root" "$tmp" 2>/dev/null)" == other ]] \
  || fail 'worker m2 did not resolve other'
[[ "$(SQUAD_MANAGER_ID=m1 /bin/bash "$tmp/current_driver.sh" "$root" "$tmp" 2>/dev/null)" == none ]] \
  || fail 'worker m1 resolved a cleared bundle'
[[ "$(/bin/bash "$tmp/current_driver.sh" "$root" "$tmp" 2>/dev/null)" == none ]] \
  || fail 'worker without an id used a manager bundle'

# --- handoff --------------------------------------------------------------

"$cli" plan handoff demo >"$tmp/handoff.out"
HANDOFF="$plan/handoff.md"
[[ -f "$HANDOFF" ]] || fail 'handoff.md not written'
grep -qF '# Squad handoff: Demo plan' "$HANDOFF" || fail 'handoff title wrong'
grep -qF '## Goal' "$HANDOFF" || fail 'plan body missing'
grep -qF '## Index' "$HANDOFF" || fail 'index missing'
grep -qF '### r1' "$HANDOFF" || fail 'r1 section missing'
grep -qF 'Sub-plan r1: split the parser.' "$HANDOFF" || fail 'r1 sub-plan missing'
grep -qF '# Evidence r1' "$HANDOFF" || fail 'r1 evidence missing'
grep -qF '# Evidence r2' "$HANDOFF" || fail 'r2 evidence missing'
grep -qF '# Evidence r3' "$HANDOFF" || fail 'r3 evidence missing'
[[ "$(grep -c '^### r1$' "$HANDOFF")" == 1 ]] || fail 'r1 section duplicated'
grep -qF '## Links' "$HANDOFF" && fail '## Links section kept'
grep -qF '/tmp/local/brief.md' "$HANDOFF" && fail 'links content kept'
grep -qF 'sk-live-abcdef123456' "$HANDOFF" && fail 'api key leaked into handoff'
grep -qF 'abcdefghijklmnop' "$HANDOFF" && fail 'bearer token leaked into handoff'
grep -qF 'dXNlcjpwYXNzd29yZA==' "$HANDOFF" && fail 'basic auth credentials leaked into handoff'
grep -qF 'AIzaSyA1234567890abcdefghijklmnopqrstu' "$HANDOFF" && fail 'google api key leaked into handoff'
[[ "$(grep -c '\[redacted\]' "$HANDOFF")" -ge 2 ]] || fail 'redaction not applied'
grep -qF 'sk-ant-api03-AAAAAAAAAAAAAAAAAAAA' "$HANDOFF" && fail 'model key leaked into handoff'
grep -qF 'AKIAABCDEFGHIJKLMNOP' "$HANDOFF" && fail 'aws key leaked into handoff'
grep -qF 'eyJhbGciOiJIUzI1NiJ9' "$HANDOFF" && fail 'jwt leaked into handoff'
grep -qF 'S3cretPass' "$HANDOFF" && fail 'url credentials leaked into handoff'
grep -qF '[redacted]@db' "$HANDOFF" || fail 'url credentials not redacted'
grep -qF 'BEGIN RSA PRIVATE KEY' "$HANDOFF" && fail 'private key leaked into handoff'
grep -qF 'MIIBOgIBAAJBAKfake' "$HANDOFF" && fail 'private key body leaked into handoff'
grep -qF '[redacted private key]' "$HANDOFF" || fail 'private key block not redacted'
grep -qF -- '- Worktree:' "$HANDOFF" && fail 'worktree line kept in handoff'
grep -qF -- '- Patch:' "$HANDOFF" && fail 'patch line kept in handoff'
grep -qF 'Handoff: ' "$tmp/handoff.out" || fail 'handoff did not print its path'

# --- tidy (archive loose legacy files) ------------------------------------

plans="$tmp/.squad/plans"
printf 'demo\n' >"$plans/.current-m1"
printf '# old brief\n' >"$plans/brief-old.md"
printf '# loose plan\n' >"$plans/plan-loose.md"
printf '# legacy brief\n' >"$plans/brief-legacy.md"
touch -t 202401150000 "$plans/brief-old.md"
touch -t 202402100000 "$plans/plan-loose.md"
touch -t 202403050000 "$plans/brief-legacy.md"
ln -s brief-old.md "$plans/link.md"

"$cli" plan tidy --dry-run >"$tmp/tidy_dry.out"
[[ "$(grep -c '^would move ' "$tmp/tidy_dry.out")" == 3 ]] || fail 'dry-run did not list 3 files'
grep -qF 'would move brief-old.md -> archive/2024-01/' "$tmp/tidy_dry.out" || fail 'dry-run month wrong'
grep -qF 'Would move 3 files to .squad/plans/archive/' "$tmp/tidy_dry.out" || fail 'dry-run summary wrong'
[[ ! -e "$plans/archive" ]] || fail 'dry-run created the archive'
[[ -f "$plans/brief-old.md" ]] || fail 'dry-run moved a file'

"$cli" plan tidy >"$tmp/tidy.out"
grep -qF 'Moved 3 files to .squad/plans/archive/' "$tmp/tidy.out" || fail 'tidy summary wrong'
[[ -f "$plans/archive/2024-01/brief-old.md" ]] || fail 'brief-old.md not archived under 2024-01'
[[ -f "$plans/archive/2024-02/plan-loose.md" ]] || fail 'plan-loose.md not archived under 2024-02'
[[ -f "$plans/archive/2024-03/brief-legacy.md" ]] || fail 'brief-legacy.md not archived under 2024-03'
[[ ! -e "$plans/brief-old.md" && ! -e "$plans/plan-loose.md" && ! -e "$plans/brief-legacy.md" ]] \
  || fail 'loose files left behind after tidy'
[[ -d "$plan" && -d "$tmp/.squad/plans/other" ]] || fail 'tidy touched a bundle'
[[ "$(cat "$plans/.current-m1")" == demo ]] || fail 'tidy touched .current-m1'
[[ -L "$plans/link.md" ]] || fail 'tidy touched a symlink'

"$cli" plan tidy >"$tmp/tidy_again.out"
grep -qF 'Moved 0 files to .squad/plans/archive/' "$tmp/tidy_again.out" || fail 'rerun did not report Moved 0'

# Name clash in the same month: keep the name, suffix -1.
printf '# old brief again\n' >"$plans/brief-old.md"
touch -t 202401150000 "$plans/brief-old.md"
"$cli" plan tidy >"$tmp/tidy_clash.out"
[[ -f "$plans/archive/2024-01/brief-old-1.md" ]] || fail 'name clash not suffixed -1'
grep -qF '# old brief again' "$plans/archive/2024-01/brief-old-1.md" || fail 'clash moved the wrong file'

# --days only moves files older than the window.
printf '# stale\n' >"$plans/stale.md"
printf '# fresh\n' >"$plans/fresh.md"
touch -t 202406010000 "$plans/stale.md"
"$cli" plan tidy --days 30 >"$tmp/tidy_days.out"
grep -qF 'Moved 1 files to .squad/plans/archive/' "$tmp/tidy_days.out" || fail '--days moved the wrong set'
[[ -f "$plans/archive/2024-06/stale.md" && -f "$plans/fresh.md" ]] || fail '--days window wrong'

# plan list skips the archive directory.
list_output="$("$cli" plan list)"
grep -q $'^archive\t' <<<"$list_output" && fail 'plan list showed the archive'

# --- list -----------------------------------------------------------------

list_output="$("$cli" plan list)"
grep -q $'^demo\t6\t' <<<"$list_output" || fail 'plan list missing demo with 6 runs'

# --- usage ----------------------------------------------------------------

"$cli" --help >"$tmp/help.out"
grep -qF 'squad-devkit plan new|list|use|current|status|tidy|handoff' "$tmp/help.out" || fail 'usage missing plan'
grep -qF 'squad-devkit telegram setup|start|stop|status|run' "$tmp/help.out" || fail 'usage lost telegram'

printf 'squad_plan_bundle_smoke: OK\n'