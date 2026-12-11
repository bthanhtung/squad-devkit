#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
# Brief verification commands: extraction from the brief, execution with a
# per-command timeout, and the squad-worker wiring that records the outcome.
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$repo_root/scripts/lib/squad-worker-verify.sh"
tmp="$(mktemp -d /tmp/squad-worker-verify.XXXXXX)"
unset TMUX TMUX_PANE SQUAD_PLAN SQUAD_DEVKIT_WORKSPACE SQUAD_WORKTREE_WORKSPACE \
  SQUAD_WORKER_WORKTREE SQUAD_MANAGER_ID SQUAD_WORKER_BRIEF_VERIFY SQUAD_WORKER_PARTIAL \
  SQUAD_WORKER_NOTIFY SQUAD_DEVKIT_FALLBACK_MANAGER
export HOME="$tmp/home" SQUAD_DEVKIT_NOTIFY=0 SQUAD_WORKER_PANES=0
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$HOME" "$tmp/bin" "$tmp/project"
export PATH="$repo_root/target/debug:$tmp/bin:$PATH"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# Extraction: fenced lines, "$ " lines, comments, headings, limit of 10.
cat >"$tmp/brief.md" <<'EOF'
# Task

Prose line without a dollar sign.

## Verification
Run these.

```sh
true
echo 'two  spaces'  # trailing note
# comment inside the block
```

$ echo ok
$ echo one-space # not a comment
## Appendix
$ echo skipped
EOF
cat >"$tmp/expected" <<'EOF'
true
echo 'two  spaces'
echo ok
echo one-space # not a comment
EOF
/bin/bash -c 'source "$1"; squad_verify_extract "$2"' _ "$lib" "$tmp/brief.md" >"$tmp/actual"
diff -u "$tmp/expected" "$tmp/actual"

# Heading levels: a deeper heading does not close the section, a same-level one does.
cat >"$tmp/levels.md" <<'EOF'
### Verification
$ echo inside
#### deeper
$ echo inside2
## same level
$ echo outside
EOF
printf 'echo inside\necho inside2\n' >"$tmp/expected"
/bin/bash -c 'source "$1"; squad_verify_extract "$2"' _ "$lib" "$tmp/levels.md" >"$tmp/actual"
diff -u "$tmp/expected" "$tmp/actual"

# No heading, or too many commands.
printf '## Notes\n$ echo nope\n' >"$tmp/none.md"
[[ -z "$(/bin/bash -c 'source "$1"; squad_verify_extract "$2"' _ "$lib" "$tmp/none.md")" ]]
{
  printf '## Verification\n'
  for index in $(seq 12); do printf '$ echo %s\n' "$index"; done
} >"$tmp/many.md"
[[ "$(/bin/bash -c 'source "$1"; squad_verify_extract "$2"' _ "$lib" "$tmp/many.md" | wc -l | tr -d ' ')" -eq 10 ]]

# Execution: per-command result lines, output indented, cwd is the given dir.
mkdir -p "$tmp/work"
touch "$tmp/work/marker.txt"
cat >"$tmp/commands" <<'EOF'
true
false
test -f marker.txt
echo boom >&2; exit 4
EOF
summary="$(/bin/bash -c 'source "$1"; squad_verify_run "$2" "$3"' _ "$lib" "$tmp/work" "$tmp/section.md" <"$tmp/commands")"
[[ "$summary" == '2 4' ]]
grep -Fx '## Auto-verification (2/4 passed)' "$tmp/section.md" >/dev/null
grep -E '^- PASS `true` \(exit 0, [0-9]+s\)$' "$tmp/section.md" >/dev/null
grep -E '^- FAIL `false` \(exit 1, [0-9]+s\)$' "$tmp/section.md" >/dev/null
grep -E '^- PASS `test -f marker.txt` \(exit 0, [0-9]+s\)$' "$tmp/section.md" >/dev/null
grep -F -- '- FAIL `echo boom >&2; exit 4` (exit 4, ' "$tmp/section.md" >/dev/null
grep -Fx '    boom' "$tmp/section.md" >/dev/null

# Timeout: a sleeping command fails with the alarm's exit status.
printf 'sleep 5\n' >"$tmp/slow"
summary="$(SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT=1 /bin/bash -c 'source "$1"; squad_verify_run "$2" "$3"' _ "$lib" "$tmp/work" "$tmp/slow.md" <"$tmp/slow")"
[[ "$summary" == '0 1' ]]
grep -E '^- FAIL `sleep 5` \(exit 142, [0-9]+s\)$' "$tmp/slow.md" >/dev/null

# Wiring through squad-worker: report section, status file and completion message.
cat >"$tmp/bin/grok" <<'EOF'
#!/usr/bin/env bash
printf 'Done.\n## Evidence\n- fake engine\n'
EOF
chmod +x "$tmp/bin/grok"
cd "$tmp/project"
squad init >/dev/null
squad join manager --role manager-devkit --client claude --protocol-version 2 >/dev/null
worker="$repo_root/scripts/squad-worker.sh"

cat >"$tmp/brief" <<'EOF'
Task body.

## Verification
```sh
true
false
```
EOF
/bin/bash "$worker" alpha --engine grok --brief-file "$tmp/brief" --no-worktree >/dev/null
status="$(ls .squad/workers/alpha-*.status)"
report="${status%.status}.md"
grep -Fx '## Auto-verification (1/2 passed)' "$report" >/dev/null
grep -E '^- FAIL `false` \(exit 1, [0-9]+s\)$' "$report" >/dev/null
grep -qx 'state=partial' "$status"
grep -qx 'brief_verify=1/2' "$status"
grep -qx 'verify=fail' "$status"
grep -qx 'reason=verification failed (1/2)' "$status"
message="$(squad receive manager)"
grep -q 'finished task .* PARTIAL (verification failed (1/2))\.' <<<"$message"
grep -q 'Verify: FAILED 1/2\.' <<<"$message"

# "$ " lines work, and a passing run says so.
printf 'Body.\n\n## Verification\n$ echo ok\n' >"$tmp/brief-pass"
/bin/bash "$worker" passing --engine grok --brief-file "$tmp/brief-pass" --no-worktree >/dev/null
grep -Fx '## Auto-verification (1/1 passed)' .squad/workers/passing-*.md >/dev/null
status="$(ls .squad/workers/passing-*.status)"
grep -qx 'state=completed' "$status"
grep -qx 'brief_verify=1/1' "$status"
grep -q 'Verify: 1/1 passed\.' <<<"$(squad receive manager)"

# No Verification heading: nothing runs and the counts stay 0/0.
printf 'Body.\n\n## Notes\nJust prose.\n' >"$tmp/brief-none"
/bin/bash "$worker" none --engine grok --brief-file "$tmp/brief-none" --no-worktree >/dev/null
! grep -F '## Auto-verification' .squad/workers/none-*.md >/dev/null
grep -qx 'brief_verify=0/0' .squad/workers/none-*.status

# SQUAD_WORKER_BRIEF_VERIFY=0 disables the step entirely.
SQUAD_WORKER_BRIEF_VERIFY=0 /bin/bash "$worker" off --engine grok --brief-file "$tmp/brief" --no-worktree >/dev/null
! grep -F '## Auto-verification' .squad/workers/off-*.md >/dev/null
grep -qx 'brief_verify=0/0' .squad/workers/off-*.status

# A command past SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT fails the run's verification
# and the worker exits 0 as partial.
printf 'Body.\n\n## Verification\n```sh\nsleep 5\n```\n' >"$tmp/brief-slow"
SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT=1 /bin/bash "$worker" slow --engine grok --brief-file "$tmp/brief-slow" --no-worktree >/dev/null
grep -Fx '## Auto-verification (0/1 passed)' .squad/workers/slow-*.md >/dev/null
grep -E '^- FAIL `sleep 5` \(exit 142, [0-9]+s\)$' .squad/workers/slow-*.md >/dev/null
status="$(ls .squad/workers/slow-*.status)"
grep -qx 'state=partial' "$status"
grep -qx 'brief_verify=0/1' "$status"
grep -qx 'reason=verification failed (0/1)' "$status"
grep -q 'Verify: FAILED 1/1\.' <<<"$(squad receive manager)"

# An explicit --verify is the authority: the brief's commands do not also run.
cat >"$tmp/brief-explicit" <<'EOF'
Body.

## Verification
```sh
false
```
EOF
/bin/bash "$worker" explicit --engine grok --brief-file "$tmp/brief-explicit" --verify true --no-worktree >/dev/null
! grep -F '## Auto-verification' .squad/workers/explicit-*.md >/dev/null
grep -qx 'brief_verify=0/0' .squad/workers/explicit-*.status

echo 'squad_worker_verify_smoke: ok'
