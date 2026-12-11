#!/usr/bin/env bash
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID ORCA_PANE_KEY SQUAD_DEVKIT_ORCA_TERMINAL
export SQUAD_DEVKIT_NOTIFY=0
repo="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/squad-routing.XXXXXX")"
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/bin" "$temp/state"
export ROUTING_LOG="$temp/log"
for cli in herdr tmux orca orca-ide; do
  cat >"$temp/bin/$cli" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$0 $*" >>"$ROUTING_LOG"
printf '{"result":{"pane":{"pane_id":"w1:p1"}}}\n'
FAKE
  chmod +x "$temp/bin/$cli"
done
cat >"$temp/bin/herdr-app" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$0 $*" >>"$ROUTING_LOG"
[[ "$1" == ls ]] || exit 1
printf '{"spaces":[{"id":"sp1","machine":null,"tabs":[{"id":"tb1","terminals":[{"terminal":"t7","pane":"p7"}]}]}]}\n'
FAKE
chmod +x "$temp/bin/herdr-app"
export PATH="$temp/bin:$PATH"
unset TMUX TMUX_PANE SQUAD_DEVKIT_ORCA_TERMINAL HERDR_ENV HERDR_PANE_ID HC_TERMINAL_ID HC_TERMINAL_SOCKET HC_SCOPE
unset ORCA_PANE_KEY ORCA_CLI_COMMAND ORCA_DEV_REPO_ROOT ZELLIJ WEZTERM_PANE KITTY_WINDOW_ID ITERM_SESSION_ID SQUAD_DEVKIT_GHOSTTY_TERMINAL
source "$repo/scripts/lib/squad-panes.sh"
squad_panes_tmux() { echo tmux >>"$ROUTING_LOG"; echo tmux-created; }
squad_panes_orca() { echo orca >>"$ROUTING_LOG"; echo orca-created; }
squad_panes_herdr_app() { echo "herdr_app:$1" >>"$ROUTING_LOG"; echo herdr-app-created; }
squad_panes_herdr() { echo "herdr:$1" >>"$ROUTING_LOG"; echo herdr-created; }
squad_panes_dashboard() { echo dashboard >>"$ROUTING_LOG"; }
run() { : >"$ROUTING_LOG"; squad_open_monitor /tmp/monitor test "$temp" "$temp/state" /tmp/dashboard; }
export TERM_PROGRAM=Apple_Terminal HERDR_PANE_ID=stale
run
grep -qx dashboard "$ROUTING_LOG"
! grep -q herdr "$ROUTING_LOG"
export HERDR_ENV=1
unset HERDR_PANE_ID
run
grep -q 'pane current --current' "$ROUTING_LOG"
grep -qx herdr:w1:p1 "$ROUTING_LOG"
export HC_TERMINAL_ID=t7
run
grep -q 'herdr-app ls' "$ROUTING_LOG"
grep -qx herdr_app:p7 "$ROUTING_LOG"
! grep -q '^herdr:' "$ROUTING_LOG"
export HC_TERMINAL_ID=missing
run 2>"$temp/error"
grep -q 'Herdr desktop terminal (missing) could not be resolved' "$temp/error"
! grep -q 'herdr_app:\|^herdr:\|^dashboard$' "$ROUTING_LOG"
export HC_TERMINAL_ID=t7
export SQUAD_DEVKIT_ORCA_TERMINAL=term-orca
run
grep -qx orca "$ROUTING_LOG"
export TMUX=test TMUX_PANE=%1
run
grep -qx tmux "$ROUTING_LOG"
echo 'PASS: native, Herdr TUI, Herdr desktop, Orca and nested tmux routing'

# Detection is shared by the split and the launcher's auto-tmux decision.
fail() { echo "Assertion failed at line ${BASH_LINENO[0]}" >&2; exit 1; }
unset TMUX TMUX_PANE SQUAD_DEVKIT_ORCA_TERMINAL HERDR_ENV HC_TERMINAL_ID SQUAD_DEVKIT_AUTO_TMUX
[[ -z "$(squad_panes_detect_backend "$temp")" ]] || fail
[[ "$(TMUX=t TMUX_PANE=%3 squad_panes_detect_backend "$temp")" == 'tmux %3' ]] || fail
[[ "$(HC_TERMINAL_ID=missing squad_panes_detect_backend "$temp")" == herdr_app ]] || fail
[[ "$(HC_TERMINAL_ID=t7 squad_panes_detect_backend "$temp")" == 'herdr_app p7' ]] || fail
mkdir -p "$temp/empty"
for cli in wezterm kitten osascript; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$temp/bin/$cli"
  chmod +x "$temp/bin/$cli"
done
# Prints the decision line, then the exit status.
auto() { local status=0; squad_panes_auto_tmux "$temp" || status=$?; echo "$status"; }
for program in Apple_Terminal vscode; do
  [[ "$(TERM_PROGRAM=$program auto)" == "yes (no split backend in $program)"$'\n0' ]] || fail
  [[ "$(TERM_PROGRAM=$program PATH="$temp/empty" auto)" == *'tmux is not installed)'$'\n2' ]] || fail
done
[[ "$(SQUAD_DEVKIT_AUTO_TMUX=0 TERM_PROGRAM=Apple_Terminal auto)" == 'no (SQUAD_DEVKIT_AUTO_TMUX=0)'$'\n1' ]] || fail
[[ "$(TMUX=t TERM_PROGRAM=Apple_Terminal auto)" == 'no (already inside tmux)'$'\n1' ]] || fail
[[ "$(ITERM_SESSION_ID=w0t0p0:ABC TERM_PROGRAM=iTerm.app auto)" == 'no (iterm split backend)'$'\n1' ]] || fail
[[ "$(WEZTERM_PANE=4 TERM_PROGRAM=WezTerm auto)" == 'no (wezterm split backend)'$'\n1' ]] || fail
[[ "$(KITTY_WINDOW_ID=2 TERM_PROGRAM=kitty auto)" == 'no (kitty split backend)'$'\n1' ]] || fail
[[ "$(SQUAD_DEVKIT_GHOSTTY_TERMINAL=G1 TERM_PROGRAM=ghostty auto)" == 'no (ghostty split backend)'$'\n1' ]] || fail
echo 'PASS: backend detection and auto-tmux decision'

# End to end: `squad-devkit --here` wraps the manager in tmux only when needed.
# SQUAD_DEVKIT_AUTO_TMUX=1 skips the interactive-terminal check for this test.
project="$temp/project"
mkdir -p "$project" "$temp/home" "$temp/notmux"
git init -q "$project"
cat >"$temp/bin/claude" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == --version ]] && { echo '2.1.328 (Claude Code)'; exit 0; }
echo manager-in-place >>"$ROUTING_LOG"
FAKE
printf '#!/usr/bin/env bash\necho GHOSTTY-7\n' >"$temp/bin/osascript-id"
chmod +x "$temp/bin/claude" "$temp/bin/osascript-id"
# A PATH without tmux: link every other command from directories that have one.
notmux_path="$temp/notmux"
IFS=: read -ra path_dirs <<<"$PATH"
for dir in "${path_dirs[@]}"; do
  [[ "$dir" != "$temp/bin" ]] || continue
  if [[ -e "$dir/tmux" ]]; then
    for file in "$dir"/*; do
      [[ "${file##*/}" == tmux || -e "$temp/notmux/${file##*/}" ]] || ln -s "$file" "$temp/notmux/${file##*/}"
    done
  else
    notmux_path+=":$dir"
  fi
done
mkdir -p "$temp/bin-notmux"
for cli in claude osascript; do ln -s "$temp/bin/$cli" "$temp/bin-notmux/$cli"; done
launch() {
  : >"$ROUTING_LOG"
  (cd "$project" && env -u TMUX -u TMUX_PANE -u ITERM_SESSION_ID HOME="$temp/home" XDG_CONFIG_HOME="$temp/home/.config" \
    SQUAD_DEVKIT_PROJECT_ROOT="$temp" SQUAD_DEVKIT_BACKEND=here SQUAD_DEVKIT_AUTO_TMUX=1 "$@" \
    "$repo/scripts/squad-devkit.sh" --no-prompt --manager claude </dev/null >"$temp/out" 2>&1) || fail
}
for program in Apple_Terminal vscode; do
  launch TERM_PROGRAM=$program
  grep -q "No split support in $program; starting the manager inside tmux session squad-devkit-" "$temp/out" || fail
  grep -q 'tmux attach-session -t squad-devkit-' "$ROUTING_LOG" || fail
  ! grep -q manager-in-place "$ROUTING_LOG" || fail
  launch TERM_PROGRAM=$program PATH="$temp/bin-notmux:$notmux_path"
  grep -q "No split support in $program: install tmux (.*) for worker monitors, or set SQUAD_DEVKIT_AUTO_TMUX=0" "$temp/out" || fail
  grep -qx manager-in-place "$ROUTING_LOG" || fail
done
launch TERM_PROGRAM=Apple_Terminal SQUAD_DEVKIT_AUTO_TMUX=0
grep -qx manager-in-place "$ROUTING_LOG" && ! grep -q 'tmux \|No split support' "$ROUTING_LOG" "$temp/out" || fail
launch TERM_PROGRAM=iTerm.app ITERM_SESSION_ID=w0t0p0:ABC SQUAD_DEVKIT_OSASCRIPT="$temp/bin/osascript"
grep -qx manager-in-place "$ROUTING_LOG" && ! grep -q 'tmux \|No split support' "$ROUTING_LOG" "$temp/out" || fail
launch TERM_PROGRAM=WezTerm WEZTERM_PANE=4
grep -qx manager-in-place "$ROUTING_LOG" && ! grep -q 'tmux \|No split support' "$ROUTING_LOG" "$temp/out" || fail
launch TERM_PROGRAM=kitty KITTY_WINDOW_ID=2
grep -qx manager-in-place "$ROUTING_LOG" && ! grep -q 'tmux \|No split support' "$ROUTING_LOG" "$temp/out" || fail
launch TERM_PROGRAM=ghostty SQUAD_DEVKIT_OSASCRIPT="$temp/bin/osascript-id"
grep -qx manager-in-place "$ROUTING_LOG" && ! grep -q 'tmux \|No split support' "$ROUTING_LOG" "$temp/out" || fail
echo 'PASS: launcher auto-tmux for Terminal.app and VS Code, opt-out and native split terminals'
