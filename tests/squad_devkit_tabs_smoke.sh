#!/usr/bin/env bash
set -euo pipefail
# Fixtures must not inherit the invoking squad session or a real terminal.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL HERDR_PANE_ID HERDR_ENV TMUX TMUX_PANE \
  WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ ITERM_SESSION_ID SQUAD_MANAGER_ID
unset SQUAD_DEVKIT_MANAGER_CONTINUE SQUAD_DEVKIT_MANAGER_RESUME
unset SQUAD_DEVKIT_WORKSPACE
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
# Name the failing command, so CI logs show where a test stopped.
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR

# bash 3.2 (macOS) does not exit on a failed [[ ]] under set -e.
fail() {
  echo "Assertion failed at line ${BASH_LINENO[0]}" >&2
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temp_directory="$(mktemp -d /tmp/squad-devkit-tabs-test.XXXXXX)"
devkit="$repo_root/scripts/squad-devkit.sh"
wrapper="$repo_root/scripts/lib/squad-devkit-manager.sh"
project_stale="$temp_directory/project-stale"
project_fresh="$temp_directory/project-fresh"
fake_bin="$temp_directory/bin"
fixtures="$temp_directory/fixtures"
sessions_dir="$temp_directory/claude-sessions"
mkdir -p "$project_stale/.squad/managers" "$project_fresh/.squad/managers" \
  "$fake_bin" "$fixtures" "$sessions_dir" "$temp_directory/home" \
  "$temp_directory/config" "$temp_directory/state"

stale_pid=""
fresh_pid=""
cleanup() {
  [[ -z "$stale_pid" ]] || kill "$stale_pid" 2>/dev/null || true
  [[ -z "$fresh_pid" ]] || kill "$fresh_pid" 2>/dev/null || true
  rm -rf "$temp_directory"
}
trap cleanup EXIT

# Two live processes stand in for the manager wrappers; the fake ps/pgrep/lsof
# below describe them to squad-devkit tabs.
sleep 300 &
stale_pid=$!
sleep 300 &
fresh_pid=$!
disown "$stale_pid" "$fresh_pid" 2>/dev/null || true

lstart_for() { date -d "@$1" '+%a %b %d %T %Y' 2>/dev/null || date -r "$1" '+%a %b %d %T %Y'; }

# The session file is keyed by a child of the wrapper pid: depth 1 is the
# Claude Code process itself, depth 2 exercises the extra level of lookup.
fixture_session() {
  local pid="$1" project="$2" start="$3" manager_id="$4" session_id="$5" depth="${6:-1}"
  local child grandchild
  child=$((pid + 100000))
  printf '%s\n' "bash $repo_root/scripts/lib/squad-devkit-manager.sh claude PROMPT" >"$fixtures/$pid.command"
  lstart_for "$start" >"$fixtures/$pid.lstart"
  printf '%s\n' "$project" >"$fixtures/$pid.cwd"
  printf '%s\n' "$pid" >"$project/.squad/managers/$manager_id.pid"
  printf '%s\n' "$child" >"$fixtures/children-$pid"
  if (( depth >= 2 )); then
    grandchild=$((pid + 200000))
    printf '/opt/homebrew/bin/node\n' >"$fixtures/$child.comm"
    printf '%s\n' "$grandchild" >"$fixtures/children-$child"
    printf '/opt/homebrew/bin/claude\n' >"$fixtures/$grandchild.comm"
    child="$grandchild"
  else
    mkdir -p "$project/.squad/roles"
    printf 'Role prompt.\n' >"$project/.squad/roles/manager-devkit.md"
    printf '/opt/homebrew/bin/claude\n' >"$fixtures/$child.comm"
  fi
  printf '{"pid":%s,"sessionId":"%s"}\n' "$child" "$session_id" >"$sessions_dir/$child.json"
}

now="$(date +%s)"
stale_session='11111111-aaaa-bbbb-cccc-111111111111'
fresh_session='22222222-aaaa-bbbb-cccc-222222222222'
# The stale tab started an hour ago and its role file changed a minute ago;
# the fresh one started an hour from now, so no watched file is newer than it.
fixture_session "$stale_pid" "$project_stale" "$((now - 3600))" manager-stale "$stale_session" 1
fixture_session "$fresh_pid" "$project_fresh" "$((now + 3600))" manager-fresh "$fresh_session" 2
touch -t "$(date -v-1M '+%Y%m%d%H%M' 2>/dev/null || date -d '1 minute ago' '+%Y%m%d%H%M')" \
  "$project_stale/.squad/roles/manager-devkit.md"
printf '%s\n' "$stale_pid" "$fresh_pid" >"$fixtures/pids"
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
cat >"$fake_bin/squad" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == join ]]; then
  echo "Joined as manager-tabtest (role: manager-devkit)"
fi
exit 0
SH
cat >"$fake_bin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${SQUAD_TABS_CAPTURE:?}"
exit 0
SH
cat >"$fake_bin/codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${SQUAD_TABS_CAPTURE:?}"
exit 0
SH
chmod +x "$fake_bin"/*

export PATH="$fake_bin:/usr/bin:/bin"
export HOME="$temp_directory/home"
export XDG_CONFIG_HOME="$temp_directory/config"
export XDG_STATE_HOME="$temp_directory/state"
export SQUAD_TABS_FIXTURES="$fixtures"
export SQUAD_DEVKIT_CLAUDE_SESSIONS_DIR="$sessions_dir"
export SQUAD_DEVKIT_CONFIG="$temp_directory/config/squad-devkit/config"
cd "$temp_directory"

listing="$(SQUAD_DEVKIT_WORKSPACE="$temp_directory" "$devkit" tabs)"
printf '%s\n' "$listing" | grep -q '^MANAGER' || fail
stale_line="$(printf '%s\n' "$listing" | grep 'manager-stale')"
fresh_line="$(printf '%s\n' "$listing" | grep 'manager-fresh')"
[[ -n "$stale_line" ]] || fail
[[ -n "$fresh_line" ]] || fail
[[ "$stale_line" == *"$stale_pid"* ]] || fail
[[ "$stale_line" == *yes:* ]] || fail
[[ "$stale_line" == *'.squad/roles/manager-devkit.md'* ]] || fail
[[ "$stale_line" == *"$project_stale"* ]] || fail
[[ "$stale_line" == *claude* ]] || fail
[[ "$fresh_line" == *"$fresh_pid"* ]] || fail
[[ "$fresh_line" == *"$project_fresh"* ]] || fail
[[ "$fresh_line" != *yes* ]] || fail
# The SESSION column shows the first 8 characters of each tab's own session.
[[ "$stale_line" == *"${stale_session:0:8}"* ]] || fail
[[ "$fresh_line" == *"${fresh_session:0:8}"* ]] || fail
# The lookup went through the child pid: no session file is keyed by a wrapper.
[[ -f "$sessions_dir/$((stale_pid + 100000)).json" ]] || fail
[[ -f "$sessions_dir/$((fresh_pid + 200000)).json" ]] || fail
[[ ! -f "$sessions_dir/$stale_pid.json" ]] || fail
[[ ! -f "$sessions_dir/$fresh_pid.json" ]] || fail

# Listing never signals a process.
kill -0 "$stale_pid" 2>/dev/null || fail
kill -0 "$fresh_pid" 2>/dev/null || fail

json="$(SQUAD_DEVKIT_WORKSPACE="$temp_directory" "$devkit" tabs --json)"
[[ "$json" == \[* ]] || fail
[[ "$json" == *']' ]] || fail
[[ "$json" == *'"manager":"manager-stale"'* ]] || fail
[[ "$json" == *'"manager":"manager-fresh"'* ]] || fail
[[ "$json" == *'"stale":true'* ]] || fail
[[ "$json" == *'"stale":false'* ]] || fail
[[ "$json" == *'"sessionId":"'"$stale_session"'"'* ]] || fail
[[ "$json" == *'"sessionId":"'"$fresh_session"'"'* ]] || fail
[[ "$json" == *'.squad/roles/manager-devkit.md'* ]] || fail
if command -v jq >/dev/null 2>&1; then
  printf '%s' "$json" | jq -e . >/dev/null || fail
fi

# No sessions: a clear line for humans, an empty array for machines.
empty_fixtures="$temp_directory/empty-fixtures"
mkdir -p "$empty_fixtures"
: >"$empty_fixtures/pids"
empty_listing="$(SQUAD_TABS_FIXTURES="$empty_fixtures" "$devkit" tabs)"
[[ "$empty_listing" == 'No running manager sessions.' ]] || fail
empty_json="$(SQUAD_TABS_FIXTURES="$empty_fixtures" "$devkit" tabs --json)"
[[ "$empty_json" == '[]' ]] || fail

# --continue rides on the Claude Code command, and only there.
dry="$("$devkit" "$project_stale" --manager claude --continue --dry-run)"
[[ "$dry" == *"cli: $fake_bin/claude "* ]] || fail
[[ "$dry" == *' --continue --append-system-prompt '* ]] || fail
[[ "$dry" == *'Manager: claude'* ]] || fail
plain="$("$devkit" "$project_stale" --manager claude --dry-run)"
[[ "$plain" != *'--continue'* ]] || fail

rejected=""
rejected_status=0
trap - ERR
rejected="$("$devkit" "$project_stale" --manager codex --continue --dry-run 2>&1)" || rejected_status=$?
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ "$rejected_status" -eq 2 ]] || fail
[[ "$rejected" == *'--continue is only supported for Claude Code'* ]] || fail

# --resume <session-id> resumes that exact conversation, Claude Code only.
resume_id='11111111-aaaa-bbbb-cccc-111111111111'
dry="$("$devkit" "$project_stale" --manager claude --resume "$resume_id" --dry-run)"
[[ "$dry" == *" --resume $resume_id --append-system-prompt "* ]] || fail
[[ "$dry" != *'--continue'* ]] || fail

bad_status=0
trap - ERR
bad="$("$devkit" "$project_stale" --manager claude --resume abc --dry-run 2>&1)" || bad_status=$?
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ "$bad_status" -eq 2 ]] || fail
[[ "$bad" == *'Invalid Claude Code session ID'* ]] || fail

rejected=""
rejected_status=0
trap - ERR
rejected="$("$devkit" "$project_stale" --manager codex --resume "$resume_id" --dry-run 2>&1)" || rejected_status=$?
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ "$rejected_status" -eq 2 ]] || fail
[[ "$rejected" == *'--resume is only supported for Claude Code'* ]] || fail

# --continue and --resume together are ambiguous.
both_status=0
trap - ERR
both="$("$devkit" "$project_stale" --manager claude --continue --resume "$resume_id" --dry-run 2>&1)" || both_status=$?
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
[[ "$both_status" -eq 2 ]] || fail
[[ "$both" == *'mutually exclusive'* ]] || fail

# The launch command the wrapper builds gets --continue or --resume, not both.
run_wrapper() {
  (
    cd "$project_stale"
    SQUAD_TABS_CAPTURE="$1" \
      SQUAD_DEVKIT_MANAGER_CONTINUE="$2" \
      SQUAD_DEVKIT_MANAGER_RESUME="${3:-}" \
      SQUAD_DEVKIT_FALLBACK_MANAGER=none \
      SQUAD_DEVKIT_SHARED_MCP=0 \
      bash "$wrapper" claude 'Role prompt.' '' >/dev/null 2>"$temp_directory/wrapper.log"
  )
}
run_wrapper "$temp_directory/capture-plain" 0
grep -qx -- '--continue' "$temp_directory/capture-plain" && fail
grep -qx -- '--resume' "$temp_directory/capture-plain" && fail
run_wrapper "$temp_directory/capture-continue" 1
grep -qx -- '--continue' "$temp_directory/capture-continue" || fail
run_wrapper "$temp_directory/capture-resume" 0 "$resume_id"
grep -qx -- '--resume' "$temp_directory/capture-resume" || fail
grep -qx -- "$resume_id" "$temp_directory/capture-resume" || fail
grep -qx -- '--continue' "$temp_directory/capture-resume" && fail

bash -n "$repo_root/scripts/lib/squad-devkit-tabs.sh"
bash -n "$repo_root/scripts/squad-devkit.sh"
bash -n "$wrapper"

echo 'PASS: tabs lists manager sessions with their session IDs and stale files; --continue/--resume are Claude Code only'