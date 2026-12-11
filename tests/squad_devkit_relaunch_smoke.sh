#!/usr/bin/env bash
set -euo pipefail
# Fixtures must not inherit the invoking squad session or a real terminal.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL HERDR_PANE_ID HERDR_ENV TMUX TMUX_PANE \
  WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ ITERM_SESSION_ID SQUAD_MANAGER_ID
unset SQUAD_DEVKIT_MANAGER_CONTINUE SQUAD_DEVKIT_MANAGER_RESUME
unset SQUAD_DEVKIT_WORKSPACE
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d /tmp/squad-devkit-relaunch-test.XXXXXX)"
devkit="$repo_root/scripts/squad-devkit.sh"
project="$temp_directory/project"
fake_bin="$temp_directory/bin"
fixtures="$temp_directory/fixtures"
herdr_log="$temp_directory/herdr.log"
sessions_dir="$temp_directory/claude-sessions"
mkdir -p "$project/.squad/managers" "$fake_bin" "$fixtures" "$sessions_dir" \
  "$temp_directory/home" "$temp_directory/config" "$temp_directory/state"

sleep_pids=()
cleanup() {
  local p
  for p in ${sleep_pids[@]+"${sleep_pids[@]}"}; do
    kill "$p" 2>/dev/null || true
  done
  rm -rf "$temp_directory"
}
trap cleanup EXIT

lstart_for() { date -d "@$1" '+%a %b %d %T %Y' 2>/dev/null || date -r "$1" '+%a %b %d %T %Y'; }

now="$(date +%s)"
pane_ids=()
# fixture_manager <manager-id> <pane> <agent-status> <stubborn:0|1> <session-id>
# An empty session-id leaves the tab without a Claude Code session file.
fixture_manager() {
  local manager_id="$1" pane="$2" status="$3" stubborn="$4" session_id="$5" pid child
  sleep 300 &
  pid=$!
  disown "$pid" 2>/dev/null || true
  sleep_pids+=("$pid")
  # The wrapper is the parent of the Claude Code process; the session file is
  # keyed by the child pid, never by the wrapper pid.
  child=$((pid + 100000))
  printf '%s\n' "bash $repo_root/scripts/lib/squad-devkit-manager.sh claude PROMPT" >"$fixtures/$pid.command"
  lstart_for "$((now - 3600))" >"$fixtures/$pid.lstart"
  printf '%s\n' "$project" >"$fixtures/$pid.cwd"
  printf '%s\n' "$child" >"$fixtures/children-$pid"
  printf '/opt/homebrew/bin/claude\n' >"$fixtures/$child.comm"
  printf '%s\n' "$pid" >"$project/.squad/managers/$manager_id.pid"
  printf '%s\n' "$pid" >>"$fixtures/pids"
  printf '%s\n' "$pid" >"$fixtures/pane-$pane.pid"
  printf '%s\n' "$status" >"$fixtures/pane-$pane.status"
  [[ "$stubborn" == 0 ]] || : >"$fixtures/pane-$pane.stubborn"
  if [[ -n "$session_id" ]]; then
    printf '{"pid":%s,"sessionId":"%s","cwd":"%s"}\n' \
      "$child" "$session_id" "$project" >"$sessions_dir/$child.json"
    [[ ! -f "$sessions_dir/$pid.json" ]] || fail
  fi
  pane_ids+=("$pane")
}

: >"$fixtures/pids"
fixture_manager idle1 p1 idle 0 11111111-1111-1111-1111-111111111111
fixture_manager idle2 p2 idle 0 22222222-2222-2222-2222-222222222222
fixture_manager busy p3 working 0 33333333-3333-3333-3333-333333333333
fixture_manager caller p4 idle 0 44444444-4444-4444-4444-444444444444
fixture_manager stubborn p5 idle 1 55555555-5555-5555-5555-555555555555
fixture_manager nosession p6 idle 0 ''
printf '%s\n' "${pane_ids[@]}" >"$fixtures/panes"
mkdir -p "$temp_directory/config/squad-devkit"
printf 'Prefer small diffs.\n' >"$temp_directory/config/squad-devkit/config"

cat >"$fake_bin/ps" <<'SH'
#!/usr/bin/env bash
pid=""
field=""
while (( $# > 0 )); do
  case "$1" in
    -p) pid="$2"; shift ;;
    -o) field="$2"; shift ;;
  esac
  shift
done
[[ -n "$pid" && -n "$field" ]] || exit 1
file="${SQUAD_TABS_FIXTURES:?}/$pid.${field%=}"
[[ -f "$file" ]] || exit 1
cat "$file"
SH
cat >"$fake_bin/pgrep" <<'SH'
#!/usr/bin/env bash
f="${SQUAD_TABS_FIXTURES:?}"
if [[ "${1:-}" == -P ]]; then
  cat "$f/children-${2:?}" 2>/dev/null || true
  exit 0
fi
cat "$f/pids" 2>/dev/null || true
SH
cat >"$fake_bin/lsof" <<'SH'
#!/usr/bin/env bash
pid=""
while (( $# > 0 )); do
  case "$1" in
    -p) pid="$2"; shift ;;
  esac
  shift
done
file="${SQUAD_TABS_FIXTURES:?}/$pid.cwd"
[[ -f "$file" ]] || exit 1
printf 'p%s\nfcwd\nn%s\n' "$pid" "$(cat "$file")"
SH
cat >"$fake_bin/herdr" <<'SH'
#!/usr/bin/env bash
f="${SQUAD_TABS_FIXTURES:?}"
case "${1:-} ${2:-}" in
  'pane list')
    printf '{"result":{"panes":['
    sep=""
    while IFS= read -r p; do
      printf '%s{"pane_id":"%s"}' "$sep" "$p"
      sep=","
    done <"$f/panes"
    printf ']}}\n'
    ;;
  'pane process-info')
    pane="$4"
    printf '{"result":{"process_info":{"foreground_process_group_id":%s}}}\n' \
      "$(cat "$f/pane-$pane.pid")"
    ;;
  'agent list')
    printf '{"result":{"agents":['
    sep=""
    while IFS= read -r p; do
      printf '%s{"pane_id":"%s","agent":"claude","agent_status":"%s"}' \
        "$sep" "$p" "$(cat "$f/pane-$p.status")"
      sep=","
    done <"$f/panes"
    printf ']}}\n'
    ;;
  'pane send-text')
    printf 'send-text %s %s\n' "$3" "$4" >>"${SQUAD_HERDR_LOG:?}"
    # /exit makes the fake manager quit, except the stubborn one.
    if [[ "$4" == '/exit' && ! -f "$f/pane-$3.stubborn" ]]; then
      kill "$(cat "$f/pane-$3.pid")" 2>/dev/null || true
    fi
    ;;
  'pane send-keys')
    printf 'send-keys %s %s\n' "$3" "$4" >>"${SQUAD_HERDR_LOG:?}"
    ;;
  *) exit 1 ;;
esac
SH
cat >"$fake_bin/squad" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fake_bin"/*

export PATH="$fake_bin:/usr/bin:/bin"
export HOME="$temp_directory/home"
export XDG_CONFIG_HOME="$temp_directory/config"
export XDG_STATE_HOME="$temp_directory/state"
export SQUAD_TABS_FIXTURES="$fixtures"
export SQUAD_DEVKIT_CLAUDE_SESSIONS_DIR="$sessions_dir"
export SQUAD_HERDR_LOG="$herdr_log"
export SQUAD_DEVKIT_CONFIG="$temp_directory/config/squad-devkit/config"
export SQUAD_DEVKIT_RELAUNCH_WAIT=2
cd "$project"

reset_log() { : >"$herdr_log"; }
pid_of() { cat "$project/.squad/managers/$1.pid"; }

# --dry-run types nothing.
reset_log
out="$(SQUAD_MANAGER_ID=caller "$devkit" relaunch --all --dry-run </dev/null)"
[[ "$out" == *'Dry run: nothing typed.'* ]] || fail
[[ ! -s "$herdr_log" ]] || fail

# Non-TTY stdin without --yes: exit 2, nothing typed.
reset_log
status=0
trap - ERR
err="$(SQUAD_MANAGER_ID=caller "$devkit" relaunch --all </dev/null 2>&1)" || status=$?
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ "$status" -eq 2 ]] || fail
[[ "$err" == *'--yes is required'* ]] || fail
[[ ! -s "$herdr_log" ]] || fail

# An unknown manager ID is an error, not a silent no-op.
status=0
trap - ERR
err="$("$devkit" relaunch no-such-manager --yes </dev/null 2>&1)" || status=$?
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ "$status" -eq 2 ]] || fail
[[ "$err" == *'Skipping no-such-manager: no running manager session.'* ]] || fail

# --yes relaunches the idle tabs only; the stubborn one is never killed.
reset_log
out="$(SQUAD_MANAGER_ID=caller "$devkit" relaunch --all --yes </dev/null)"
printf '%s\n' "$out"
[[ "$out" == *'Skipping busy'*'working'* ]] || fail
[[ "$out" == *'Skipping caller'*'this tab'* ]] || fail
[[ "$out" == *'Skipping stubborn'*'not killed'* ]] || fail
# No Claude session file on the wrapper or its children: skipped before /exit.
nosession_pid="$(pid_of nosession)"
[[ "$out" == *"Skipping nosession (pid $nosession_pid): no Claude session id for pid $nosession_pid; not relaunched."* ]] || fail

for pane in p1 p2; do
  if [[ "$pane" == p1 ]]; then
    session_id='11111111-1111-1111-1111-111111111111'
  else
    session_id='22222222-2222-2222-2222-222222222222'
  fi
  expected="send-text $pane /exit
send-keys $pane Enter
send-text $pane squad-devkit --resume $session_id
send-keys $pane Enter"
  [[ "$(grep " $pane " "$herdr_log")" == "$expected" ]] || fail
done
[[ "$(grep -c . "$herdr_log")" -eq 10 ]] || fail
# Order: p1 fully before p2.
[[ "$(grep -n 'send-text p1 squad-devkit --resume' "$herdr_log" | cut -d: -f1)" -lt \
  "$(grep -n 'send-text p2 /exit' "$herdr_log" | cut -d: -f1)" ]] || fail

# Working, caller, and session-less panes were never typed into.
grep -q ' p3 ' "$herdr_log" && fail
grep -q ' p4 ' "$herdr_log" && fail
grep -q ' p6 ' "$herdr_log" && fail
# Stubborn: /exit typed, no resume, still alive.
grep -q 'send-text p5 /exit' "$herdr_log" || fail
grep -q 'send-text p5 squad-devkit --resume' "$herdr_log" && fail
kill -0 "$(pid_of stubborn)" 2>/dev/null || fail
# The relaunched managers exited on their own.
kill -0 "$(pid_of idle1)" 2>/dev/null && fail
kill -0 "$(pid_of idle2)" 2>/dev/null && fail
kill -0 "$(pid_of busy)" 2>/dev/null || fail
kill -0 "$(pid_of caller)" 2>/dev/null || fail

# Default selection is stale tabs only (checked at the end of this file).

# A stale tab is picked by default and still resumed with its own session.
# Only the tabs still running are candidates now.
: >"$fixtures/pids"
for manager_id in busy caller stubborn nosession; do
  cat "$project/.squad/managers/$manager_id.pid" >>"$fixtures/pids"
done
rm -f "$project/.squad/managers/idle1.pid" "$project/.squad/managers/idle2.pid"
printf '%s\n' 'Prefer small diffs.' >"$temp_directory/config/squad-devkit/config"
reset_log
out="$(SQUAD_MANAGER_ID=caller "$devkit" relaunch --dry-run </dev/null)"
printf '%s\n' "$out"
[[ "$out" == *'Relaunch plan:'* ]] || fail
[[ "$out" == *'stubborn (pid'* ]] || fail
[[ "$out" == *'Skipping busy'* ]] || fail
[[ "$out" == *'Skipping caller'* ]] || fail
[[ "$out" == *'Skipping nosession'* ]] || fail
[[ "$out" == *'Dry run: nothing typed.'* ]] || fail
[[ ! -s "$herdr_log" ]] || fail

echo 'PASS: relaunch resumes each idle stale tab with its own session ID, skips working/caller/session-less tabs, never kills a stubborn manager'