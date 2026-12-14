#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/squad-swarm-clarity.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
mkdir -p "$HOME" "$tmp/ws/.squad/workers" "$tmp/ws/.squad/wt-ready"

since=1700000000
workers_dir="$tmp/ws/.squad/workers"

cat >"$tmp/ws/.squad/workers/dev-fail.patch" <<'PATCH'
diff --git a/src/app.ts b/src/app.ts
--- a/src/app.ts
+++ b/src/app.ts
@@ -1,2 +1,4 @@
+line1
+line2
-old1
PATCH

cat >"$tmp/ws/.squad/workers/dev-fail.log" <<'LOG'
{"type":"item.completed","item":{"type":"command_execution","command":"/bin/zsh -lc \\"}}
{"type":"item.completed","item":{"type":"agent_message","text":"Tests failed on auth check"}}
LOG

cat >"$workers_dir/dev-fail-1.status" <<EOF
worker=dev-fail
started=$since
finished=$((since + 120))
plan=none
state=failed
exit=1
reason=auth tests failed
gates=lint:pass,tests:fail
engine=codex
model=gpt-6.2-sol
actual_model=gpt-6.2-sol
tokens_in=1000000
tokens_cached=500000
tokens_out=100000
cost_status=unknown
title=Codex gpt-6.2-sol strong default profile. High risk and complexity, Fix loopback auth
patch=$tmp/ws/.squad/workers/dev-fail.patch
log=$tmp/ws/.squad/workers/dev-fail.log
manager=manager-2
EOF

cat >"$workers_dir/dev-ready-1.status" <<EOF
worker=dev-ready
started=$((since + 10))
finished=$((since + 60))
plan=none
state=completed
engine=codex
model=gpt-6.2-sol
tokens_in=500000
tokens_cached=0
tokens_out=50000
cost_status=unknown
worktree=$tmp/ws/.squad/wt-ready
title=Codex gpt-6.2-sol fast default profile. Low risk, Clean up unused imports
manager=manager-2
EOF

cd "$tmp/ws"
out="$(COLUMNS=150 LINES=45 NO_COLOR=1 SQUAD_MANAGER_ID=manager-2 /bin/bash "$repo/scripts/squad-orchestration.sh" --layout g2 --once --since "$since" "$workers_dir")"

for expected in \
  'PLAN DAG · no plan tasks (0 run · 1 fail · 1 ready)' \
  '2 workers (0 run · 1 fail · 1 ready)' \
  'gates fail: tests · auth tests failed' \
  '1f +2/-1' \
  'Fix loopback auth' \
  '$3.5500 est' \
  '$2.05 (est)' \
  'Tests failed on auth check'
do
  grep -Fq "$expected" <<<"$out" || {
    echo "FAIL: missing '$expected' in g2 output" >&2
    printf '%s\n' "$out" >&2
    exit 1
  }
done

# Ensure bare shell wrapper line is filtered when meaningful lines exist.
if grep -Fq '/bin/zsh -lc \' <<<"$out"; then
  echo "FAIL: bare shell wrapper line should have been filtered from tail" >&2
  exit 1
fi

echo "PASS: squad_swarm_clarity_smoke"
