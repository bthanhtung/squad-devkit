#!/usr/bin/env bash
# Checks the monitor pane layout helpers: at most SQUAD_WORKER_MAX_PANES live
# panes per manager, new panes stacked into the largest live monitor and never
# smaller than SQUAD_WORKER_PANE_MIN_ROWS rows, the herdr split ratio leaving
# the manager 60%, and the pane closed when its monitor exits.
set -euo pipefail
# Never reach a real terminal; this test installs its own fake herdr/tmux/wezterm.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID HC_TERMINAL_ID SQUAD_DEVKIT_ORCA_TERMINAL ORCA_PANE_KEY
# A worker shell disables panes for its own children; this test drives them.
unset SQUAD_WORKER_PANES SQUAD_WORKER_DASHBOARD SQUAD_WORKER_MAX_PANES SQUAD_WORKER_PANE_MIN_ROWS
unset SQUAD_WORKER_PANE_LINGER SQUAD_WORKER_PANE_HOLD
trap 'echo "Failed at line $LINENO: $BASH_COMMAND" >&2' ERR
fail() { echo "Assertion failed at line ${BASH_LINENO[0]}: $*" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo 'SKIP: jq is needed for the pane listings'; exit 0; }

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
monitor="$repo_root/scripts/squad-worker-monitor.sh"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/squad-panes.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT
test_bin="$test_root/bin"
state_dir="$test_root/state"
workspace="$test_root/workspace"
export WORKER_HERDR_LOG="$test_root/herdr.log"
mkdir -p "$test_bin" "$state_dir" "$workspace"
export PATH="$test_bin:$PATH"
: >"$WORKER_HERDR_LOG"

# A fake herdr keeping a pane table (id rows tab width label) so `pane list`
# and splits see the layout the helpers just changed. `--ratio` is the share
# kept by the original pane; `pane resize --direction right` shrinks the pane.
cat >"$test_bin/herdr" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$WORKER_HERDR_LOG"
panes="$WORKER_HERDR_LOG.panes"
touch "$panes"
field() { awk -v id="$1" -v column="$2" '$1 == id { print $column; exit }' "$panes"; }
case "$1 $2" in
  'pane current')
    printf '{"result":{"pane":{"pane_id":"w1:pM"}}}\n' ;;
  'pane list')
    printf '{"result":{"panes":['
    separator=''
    while read -r id rows tab width label; do
      [[ -n "$id" ]] || continue
      printf '%s{"pane_id":"%s","label":"%s","tab_id":"%s","rows":%s}' \
        "$separator" "$id" "$label" "$tab" "$rows"
      separator=,
    done <"$panes"
    printf ']}}\n' ;;
  'pane process-info')
    printf '{"result":{"process_info":{"foreground_processes":[{"name":"squad-worker-monitor.sh","pid":42}],"shell_pid":1}}}\n' ;;
  'pane split')
    target="$3"
    rows="$(field "$target" 2)"
    tab="$(field "$target" 3)"
    width="$(field "$target" 4)"
    if [[ -z "$rows" ]]; then
      echo '{"error":{"code":"pane_not_found"}}'
      exit 0
    fi
    width="${width:-100}"
    if [[ "$*" == *'--direction down'* ]]; then
      new_rows=$(( rows / 2 ))
      new_width="$width"
      awk -v id="$target" -v rows="$new_rows" \
        '$1 == id { $2 = $2 - rows; print; next } { print }' "$panes" >"$panes.tmp"
      mv "$panes.tmp" "$panes"
    else
      ratio=0.5
      if [[ "$*" =~ --ratio[[:space:]]+([0-9.]+) ]]; then ratio="${BASH_REMATCH[1]}"; fi
      new_rows="$rows"
      kept="$(awk -v width="$width" -v ratio="$ratio" 'BEGIN { printf "%d", ratio * width + 0.5 }')"
      new_width=$(( width - kept ))
      awk -v id="$target" -v width="$kept" \
        '$1 == id { $4 = width; print; next } { print }' "$panes" >"$panes.tmp"
      mv "$panes.tmp" "$panes"
    fi
    id="w1:p$(grep -c '^pane split' "$WORKER_HERDR_LOG")"
    printf '%s %s %s %s \n' "$id" "$new_rows" "${tab:-t1}" "$new_width" >>"$panes"
    printf '{"result":{"pane":{"pane_id":"%s","focused":false}}}\n' "$id" ;;
  'pane layout')
    printf '{"result":{"layout":{"area":{"width":100},"panes":['
    separator=''
    while read -r id rows tab width label; do
      [[ -n "$id" ]] || continue
      printf '%s{"pane_id":"%s","rect":{"width":%s,"height":%s}}' \
        "$separator" "$id" "${width:-100}" "${rows:-40}"
      separator=,
    done <"$panes"
    printf ']}}}\n' ;;
  'pane resize')
    pane='' direction='' amount=''
    while (( $# > 0 )); do
      case "$1" in
        --pane) pane="$2"; shift 2 ;;
        --direction) direction="$2"; shift 2 ;;
        --amount) amount="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    width="$(field "$pane" 4)"
    [[ -n "$width" && -n "$amount" ]] || exit 0
    delta="$(awk -v amount="$amount" 'BEGIN { printf "%d", amount * 100 + 0.5 }')"
    if [[ "$direction" == right ]]; then new_width=$(( width - delta )); else new_width=$(( width + delta )); fi
    awk -v id="$pane" -v width="$new_width" \
      '$1 == id { $4 = width; print; next } { print }' "$panes" >"$panes.tmp"
    mv "$panes.tmp" "$panes" ;;
  'pane rename')
    label="${*:4}"
    awk -v id="$3" -v label="$label" \
      '$1 == id { print $1, $2, $3, $4, label; next } { print }' "$panes" >"$panes.tmp"
    mv "$panes.tmp" "$panes" ;;
  'pane close')
    awk -v id="$3" '$1 != id' "$panes" >"$panes.tmp"
    mv "$panes.tmp" "$panes" ;;
  'pane run')
    if [[ -n "${HERDR_EXEC_RUN:-}" ]]; then /bin/sh -c "${*:4}"; fi ;;
esac
EOF
chmod +x "$test_bin/herdr"

# A dashboard would open a window instead of a pane; it must never run when a
# backend deliberately opens nothing.
cat >"$test_bin/x-terminal-emulator" <<'EOF'
#!/usr/bin/env bash
printf 'dashboard %s\n' "$*" >>"$WORKER_HERDR_LOG"
EOF
chmod +x "$test_bin/x-terminal-emulator"
export DISPLAY=:0

# Fake tmux and WezTerm/Kitty for the cap, the row probe and the close wrappers.
cat >"$test_bin/tmux" <<'EOF'
#!/usr/bin/env bash
printf 'tmux %s\n' "$*" >>"$WORKER_HERDR_LOG"
case "$1" in
  list-panes) printf '%s\n' "$PANE_TITLES" ;;
  split-window) printf '%%99\n' ;;
esac
EOF
cat >"$test_bin/wezterm" <<'EOF'
#!/usr/bin/env bash
printf 'wezterm %s\n' "$*" >>"$WORKER_HERDR_LOG"
if [[ "$2" == list ]]; then
  printf '[{"pane_id":71,"size":{"rows":%s}}]\n' "${WEZTERM_ROWS:-40}"
elif [[ "$2" == split-pane ]]; then
  echo 81
fi
EOF
cat >"$test_bin/kitten" <<'EOF'
#!/usr/bin/env bash
printf 'kitten %s\n' "$*" >>"$WORKER_HERDR_LOG"
echo 91
EOF
chmod +x "$test_bin/tmux" "$test_bin/wezterm" "$test_bin/kitten"

cat >"$test_root/monitor.sh" <<'EOF'
#!/usr/bin/env bash
echo monitor
EOF
chmod +x "$test_root/monitor.sh"

source "$repo_root/scripts/lib/squad-panes.sh"

export HERDR_ENV=1 HERDR_PANE_ID=w1:pM
open_pane() {
  squad_open_monitor "$test_root/monitor.sh" "$1 · grok" "$workspace" "$state_dir" \
    "$test_root/dashboard.sh"
}

# Six workers: the fifth and sixth are refused because four panes are live, and
# later panes stack in the monitor column instead of opening new columns.
printf 'w1:pM 40 t1 100 manager\n' >"$WORKER_HERDR_LOG.panes"
for index in 1 2 3 4 5 6; do
  open_pane "w$index" 2>>"$test_root/stderr"
done
[[ "$(wc -l <"$WORKER_HERDR_LOG.panes" | tr -d ' ')" == 5 ]] || fail 'expected the manager plus four panes'
[[ "$(grep -c 'pane limit reached' "$test_root/stderr")" == 2 ]] || fail 'expected the limit line twice'
[[ "$(grep -c '^dashboard' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'no dashboard window while panes are capped'
grep -qx "pane split w1:pM --direction right --ratio 0.6 --cwd $workspace --no-focus" "$WORKER_HERDR_LOG"
[[ "$(grep -c '^pane split w1:pM --direction right' "$WORKER_HERDR_LOG")" == 1 ]] || fail 'the manager is split to the right once'
[[ "$(grep -c '^pane split w1:p1 --direction down' "$WORKER_HERDR_LOG")" == 2 ]] || fail 'p1 is split first, again while tied for largest'
[[ "$(grep -c '^pane split w1:p2 --direction down' "$WORKER_HERDR_LOG")" == 1 ]] || fail 'p2 is split once it is the largest'
[[ -z "$(awk 'NR > 1 && $2 < 8' "$WORKER_HERDR_LOG.panes")" ]] || fail 'a pane was split below the row floor'
# --ratio is the original pane's share: 0.6 leaves the manager 60% and the
# monitor column 40%, so the guard must not resize anything.
[[ "$(awk '$1 == "w1:pM" { print $4 }' "$WORKER_HERDR_LOG.panes")" -ge 60 ]] ||
  fail 'the manager pane must keep at least 60% of the width'
monitor_width="$(awk '$1 == "w1:p1" { print $4 }' "$WORKER_HERDR_LOG.panes")"
(( monitor_width <= 40 )) || fail 'the monitor column is wider than 40% of the tab'
[[ "$(grep -c '^pane resize --pane' "$WORKER_HERDR_LOG")" == 0 ]] ||
  fail 'a column already at 40% must not be resized'
grep -q '^pane run w1:p1 .*/monitor\.sh; herdr pane close w1:p1' "$WORKER_HERDR_LOG"
grep -qx 'pane rename w1:p1 w1 · grok' "$WORKER_HERDR_LOG"

# A wider column is narrowed with `--direction right` (which shrinks the
# right-hand pane), never widened.
printf 'w1:pM 40 t1 100 manager\nw1:p9 40 t1 60 w9 · grok\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
squad_panes_herdr_narrow w1:p9
[[ "$(awk '$1 == "w1:p9" { print $4 }' "$WORKER_HERDR_LOG.panes")" == 40 ]] ||
  fail 'narrow must bring a 60% monitor column down to 40%'
[[ "$(grep -c '^pane resize --pane w1:p9 --direction right' "$WORKER_HERDR_LOG")" == 1 ]] ||
  fail 'narrow must shrink the monitor with --direction right'

# A live monitor already at the floor is not split, and no dashboard opens.
rm -f "$state_dir"/.dashboard-*
printf 'w1:pM 40 t1 100 manager\nw1:pX 10 t1 40 w9 · grok\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
open_pane w9 2>>"$test_root/stderr"
[[ "$(grep -c '^pane split' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'a pane below twice the row floor must not be split'
[[ "$(grep -c '^dashboard' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'no dashboard window when the split is refused'
grep -q 'no room for another pane' "$test_root/stderr"

# A herdr that does not report rows still stacks into the live column.
printf 'w1:pM 40 t1 100 manager\nw1:pZ 0 t1 100 w7 · grok\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
open_pane w7 2>>"$test_root/stderr"
grep -qx "pane split w1:pZ --direction down --cwd $workspace --no-focus" "$WORKER_HERDR_LOG" ||
  fail 'an unknown row count must not block a stack'

# SQUAD_WORKER_MAX_PANES caps the panes below the default.
printf 'w1:pM 40 t1 100 manager\nw1:pZ 40 t1 40 w7 · grok\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
SQUAD_WORKER_MAX_PANES=1 open_pane w11 2>>"$test_root/stderr"
[[ "$(grep -c '^pane split' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'SQUAD_WORKER_MAX_PANES must be honoured'
grep -q 'pane limit reached (SQUAD_WORKER_MAX_PANES=1)' "$test_root/stderr"

# SQUAD_WORKER_PANE_MIN_ROWS raises the floor: 20 rows no longer splits.
printf 'w1:pM 40 t1 100 manager\nw1:pY 20 t1 40 w8 · grok\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
SQUAD_WORKER_PANE_MIN_ROWS=12 open_pane w8 2>>"$test_root/stderr"
[[ "$(grep -c '^pane split' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'SQUAD_WORKER_PANE_MIN_ROWS must be honoured'

# A required split accepts the refusal too: the worker runs unpaned instead of
# failing, and still opens no dashboard window.
rm -f "$state_dir"/.dashboard-*
printf 'w1:pM 40 t1 100 manager\nw1:pX 10 t1 40 w9 · grok\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
squad_open_monitor "$test_root/monitor.sh" 'w9 · grok' "$workspace" "$state_dir" "$test_root/dashboard.sh" required 2>/dev/null ||
  fail 'a required split must accept a deliberate refusal'
[[ "$(grep -c '^dashboard' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'no dashboard window for a required split'

# The monitor's exit closes its herdr pane instead of leaving a dead one.
rm -f "$state_dir"/.dashboard-*
printf 'w1:pM 40 t1 100 manager\n' >"$WORKER_HERDR_LOG.panes"
: >"$WORKER_HERDR_LOG"
export HERDR_EXEC_RUN=1
open_pane w10
unset HERDR_EXEC_RUN
grep -qx 'pane close w1:p1' "$WORKER_HERDR_LOG"
[[ -z "$(awk '$1 == "w1:p1"' "$WORKER_HERDR_LOG.panes")" ]] || fail 'the closed pane must be gone from the list'

# The tmux cap counts titled monitor panes and never splits past the limit.
: >"$WORKER_HERDR_LOG"
PANE_TITLES=$'shell\nm1 · codex\nm2 · codex\nm3 · codex\nm4 · codex'
if PANE_TITLES="$PANE_TITLES" squad_panes_tmux '%1' '' "$test_root/monitor.sh" 'm5 · codex' "$workspace"; then
  fail 'tmux must refuse a fifth monitor pane'
fi
[[ "$(grep -c '^tmux split-window' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'a capped tmux split must not run'
PANE_TITLES=$'shell\nm1 · codex' squad_panes_tmux '%1' '' "$test_root/monitor.sh" 'm2 · codex' "$workspace" >/dev/null
grep -q '^tmux split-window -d -h -P -F #{pane_id} -t %1 ' "$WORKER_HERDR_LOG" || fail 'tmux must split below the cap'

# WezTerm stacking respects the row floor and closes the pane on exit.
: >"$WORKER_HERDR_LOG"
if WEZTERM_ROWS=10 squad_panes_wezterm 3 71 "$test_root/monitor.sh" title "$workspace" state >/dev/null; then
  fail 'WezTerm must refuse a stack below twice the row floor'
fi
[[ "$(grep -c '^wezterm cli split-pane' "$WORKER_HERDR_LOG")" == 0 ]] || fail 'a refused WezTerm stack must not split'
created="$(WEZTERM_ROWS=40 squad_panes_wezterm 3 71 "$test_root/monitor.sh" title "$workspace" state)"
[[ "$created" == 81 ]] || fail 'WezTerm must return the new pane id'
grep -q '^wezterm cli split-pane --pane-id 71 --bottom --cwd .* -- sh -c .*monitor\.sh; wezterm cli kill-pane --pane-id' "$WORKER_HERDR_LOG" ||
  fail 'WezTerm must close the pane when the monitor exits'

# Kitty closes its window when the monitor exits.
: >"$WORKER_HERDR_LOG"
created="$(squad_panes_kitty 5 91 "$test_root/monitor.sh" 'k · grok' "$workspace" state)"
[[ "$created" == 91 ]] || fail 'Kitty must return the new window id'
grep -q 'sh -c .*monitor\.sh; kitten @ close-window --match "id:\$KITTY_WINDOW_ID"' "$WORKER_HERDR_LOG" ||
  fail 'Kitty must close the window when the monitor exits'

# A finished monitor leaves at once with LINGER=0 and waits for Enter with -1.
export XDG_STATE_HOME="$test_root/xdg" HOME="$test_root/home"
mkdir -p "$XDG_STATE_HOME/squad-devkit" "$HOME"
status="$test_root/status"
: >"$test_root/run.log"
printf 'worker=linger\nengine=codex\nrole=dev\nstate=completed\nstarted=%s\nlog=%s\n' \
  "$(date +%s)" "$test_root/run.log" >"$status"
SQUAD_WORKER_PANE_LINGER=0 COLUMNS=80 /bin/bash "$monitor" "$status" </dev/null >/dev/null 2>&1 &
linger_pid=$!
for _ in 1 2 3 4 5 6; do
  kill -0 "$linger_pid" 2>/dev/null || break
  sleep 0.5
done
if kill -0 "$linger_pid" 2>/dev/null; then
  kill "$linger_pid" 2>/dev/null || true
  fail 'LINGER=0 must close the pane without waiting'
fi
wait "$linger_pid" 2>/dev/null || true

( sleep 2; printf '\n' ) | SQUAD_WORKER_PANE_LINGER=-1 COLUMNS=80 \
  /bin/bash "$monitor" "$status" >/dev/null 2>&1 &
linger_pid=$!
sleep 1
kill -0 "$linger_pid" 2>/dev/null || fail 'LINGER=-1 must wait for Enter'
wait "$linger_pid" 2>/dev/null || true

echo 'squad panes smoke tests passed'
