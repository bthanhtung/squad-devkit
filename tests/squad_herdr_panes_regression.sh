#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal; this test installs its own fake herdr.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID SQUAD_WORKER_MAX_PANES SQUAD_WORKER_PANE_MIN_ROWS
unset SQUAD_WORKER_PANES SQUAD_WORKER_DASHBOARD
unset HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE
repo="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d /tmp/squad-herdr-panes.XXXXXX)"
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/bin" "$temp/state"
export HERDR_TEST_LOG="$temp/log"
export HERDR_TEMP="$temp"
# A fake herdr keeping a pane table (id rows tab width label) so `pane list`,
# splits and `pane layout` see the layout the helpers just changed. `--ratio`
# is the share kept by the original pane; `pane resize --direction right`
# shrinks the right-hand pane.
cat >"$temp/bin/herdr" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HERDR_TEST_LOG"
panes="${HERDR_TEMP:-}/panes"
touch "$panes"
field() { awk -v id="$1" -v column="$2" '$1 == id { print $column; exit }' "$panes"; }
case "$1 $2" in
  'pane current')
    [[ "${FAIL_CURRENT:-0}" != 1 ]] || exit 1
    printf '{"result":{"pane":{"pane_id":"w1:p1"}}}\n' ;;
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
    pane_id=""
    prev=""
    for arg in "$@"; do
      if [[ "$prev" == "--pane" ]]; then
        pane_id="$arg"
        break
      fi
      prev="$arg"
    done
    fixture="${HERDR_TEMP:-}/pinfo-${pane_id}.json"
    if [[ -n "$pane_id" && -f "$fixture" ]]; then
      cat "$fixture"
    else
      printf '{"result":{}}\n'
    fi ;;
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
    id="w9:p$(grep -c '^pane split' "$HERDR_TEST_LOG")"
    printf '%s %s %s %s \n' "$id" "$new_rows" "${tab:-t1}" "$new_width" >>"$panes"
    printf '{\n "result": {"pane": {"pane_id": "%s"}}\n}\n' "$id" ;;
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
    exit 0 ;;
esac
FAKE
chmod +x "$temp/bin/herdr"
export PATH="$temp/bin:$PATH"
unset TMUX TMUX_PANE SQUAD_DEVKIT_ORCA_TERMINAL HERDR_PANE_ID
export HERDR_ENV=1

# The manager plus the panes the reap step inspects: a bare shell in the tab, a
# running orchestra, an unlabeled pane, and a pane in another tab.
cat >"$temp/panes" <<'EOF'
w1:p1 40 t1 100 manager
w1:p3 40 t1 40 squad orchestration
w1:p4 40 t1 40 squad orchestration
w1:p5 40 t1 40
w1:p6 40 t2 40 squad orchestration
EOF

cat >"$temp/pinfo-w1:p3.json" <<'EOF'
{
  "result": {
    "process_info": {
      "foreground_processes": [{"argv": ["-zsh"], "name": "zsh", "pid": 1290}],
      "shell_pid": 1290
    }
  }
}
EOF

cat >"$temp/pinfo-w1:p4.json" <<'EOF'
{
  "result": {
    "process_info": {
      "foreground_processes": [{"argv": ["bash", "squad-orchestration.sh"], "name": "squad-orchestration.sh", "pid": 1300}],
      "shell_pid": 1290
    }
  }
}
EOF

cat >"$temp/pinfo-w1:p5.json" <<'EOF'
{
  "result": {
    "process_info": {
      "foreground_processes": [{"argv": ["-zsh"], "name": "zsh", "pid": 1295}],
      "shell_pid": 1295
    }
  }
}
EOF

cat >"$temp/pinfo-w1:p6.json" <<'EOF'
{
  "result": {
    "process_info": {
      "foreground_processes": [{"argv": ["-zsh"], "name": "zsh", "pid": 1296}],
      "shell_pid": 1296
    }
  }
}
EOF

source "$repo/scripts/lib/squad-panes.sh"
squad_panes_dashboard() { echo dashboard >>"$HERDR_TEST_LOG"; }
title='test worker · grok'
squad_open_monitor /tmp/monitor.sh "$title" "$temp" "$temp/state" /tmp/dashboard.sh
grep -qx 'pane current --current' "$HERDR_TEST_LOG"
# --ratio is the share kept by the original pane: 0.6 leaves the manager 60%.
grep -qx "pane split w1:p1 --direction right --ratio 0.6 --cwd $temp --no-focus" "$HERDR_TEST_LOG"
grep -qx 'pane run w9:p1 /tmp/monitor.sh; herdr pane close w9:p1 >/dev/null 2>&1 || true' "$HERDR_TEST_LOG"
grep -qx 'pane close w1:p3' "$HERDR_TEST_LOG"
[[ "$(grep -c '^pane close' "$HERDR_TEST_LOG")" -eq 1 ]]
[[ "${SQUAD_PANES_REAPED:-0}" -eq 1 ]]
[[ "$(cat "$temp/state/.herdr-w1_p1.last")" == w9:p1 ]]
[[ "$(awk '$1 == "w1:p1" { print $4 }' "$temp/panes")" -ge 60 ]]
[[ "$(awk '$1 == "w9:p1" { print $4 }' "$temp/panes")" -le 40 ]]
[[ "$(grep -c '^pane resize --pane' "$HERDR_TEST_LOG")" == 0 ]]
: >"$HERDR_TEST_LOG"
export HERDR_PANE_ID=w1:p1
squad_open_monitor /tmp/monitor.sh "$title" "$temp" "$temp/state" /tmp/dashboard.sh
! grep -q 'pane current' "$HERDR_TEST_LOG"
# A live monitor column is stacked into, never split beside the manager.
grep -qx "pane split w9:p1 --direction down --cwd $temp --no-focus" "$HERDR_TEST_LOG"
! grep -q 'pane split w1:p1 --direction right' "$HERDR_TEST_LOG"
: >"$HERDR_TEST_LOG"
unset HERDR_PANE_ID
export FAIL_CURRENT=1
squad_open_monitor /tmp/monitor.sh "$title" "$temp" "$temp/state" /tmp/dashboard.sh
! grep -q 'pane split' "$HERDR_TEST_LOG"
grep -qx dashboard "$HERDR_TEST_LOG"
unset FAIL_CURRENT

# A monitor column that came out wider than 40% is narrowed with --direction
# right (which shrinks the pane), never widened.
printf 'w1:p1 40 t1 100 manager\nw9:p2 40 t1 60 %s\n' "$title" >"$temp/panes"
: >"$HERDR_TEST_LOG"
squad_panes_herdr_narrow w9:p2
[[ "$(awk '$1 == "w9:p2" { print $4 }' "$temp/panes")" == 40 ]]
[[ "$(grep -c '^pane resize --pane w9:p2 --direction right' "$HERDR_TEST_LOG")" == 1 ]]

# Empty or missing pane list fixture does not break or close anything
: >"$HERDR_TEST_LOG"
: >"$temp/panes"
SQUAD_PANES_REAPED=0
squad_panes_herdr_reap_stale w1:p1
[[ "$SQUAD_PANES_REAPED" -eq 0 ]]
! grep -q 'pane close' "$HERDR_TEST_LOG"

: >"$HERDR_TEST_LOG"
rm -f "$temp/panes"
squad_panes_herdr_reap_stale w1:p1
[[ "$SQUAD_PANES_REAPED" -eq 0 ]]
! grep -q 'pane close' "$HERDR_TEST_LOG"

echo 'PASS: Herdr caller resolution, ratio, stacking, JSON parsing, focus and unresolved caller'