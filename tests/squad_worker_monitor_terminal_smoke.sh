#!/usr/bin/env bash
# The worker monitor fits any terminal: no line wider than COLUMNS, no colour
# with NO_COLOR, no escapes at all with TERM=dumb, and only ASCII when the
# locale is not UTF-8. Runs the monitor with /bin/bash (3.2 on macOS).
set -euo pipefail
# Never reach a real terminal from a test.
unset SQUAD_DEVKIT_GHOSTTY_TERMINAL GHOSTTY_SURFACE_ID WEZTERM_PANE KITTY_WINDOW_ID ZELLIJ TMUX TMUX_PANE \
  HERDR_PANE_ID HERDR_ENV ITERM_SESSION_ID
export SQUAD_WORKER_PANES=0 SQUAD_DEVKIT_NOTIFY=0
unset SQUAD_WORKER_VIEW SQUAD_DEVKIT_ORCA_TERMINAL SQUAD_DEVKIT_GHOSTTY_TERMINAL SQUAD_MANAGER_ID SQUAD_AGENT_ID \
  SQUAD_DEVKIT_WORKSPACE SQUAD_WORKTREE_WORKSPACE SQUAD_DEVKIT_SESSION_START SQUAD_ASCII NO_COLOR \
  SQUAD_ORCA_CLOSE_ON_EXIT SQUAD_WORKER_MONITOR_READY SQUAD_WORKER_PANE_LINGER
root="$(cd "$(dirname "$0")/.." && pwd)"
monitor="$root/scripts/squad-worker-monitor.sh"
command -v python3 >/dev/null 2>&1 || { echo 'SKIP: python3 is needed to measure display width'; exit 0; }
utf8_locale=""
for candidate in en_US.UTF-8 C.UTF-8 C.utf8 en_US.utf8; do
  if locale -a 2>/dev/null | grep -qx "$candidate"; then utf8_locale="$candidate"; break; fi
done
[[ -n "$utf8_locale" ]] || utf8_locale=en_US.UTF-8

tmp="$(mktemp -d)"
sleeper=""
trap '[[ -z "$sleeper" ]] || kill "$sleeper" 2>/dev/null || true; rm -rf "$tmp"' EXIT
workers="$tmp/.squad/workers"
mkdir -p "$workers" "$tmp/bin" "$tmp/out"
log="$workers/run.log"
report="$workers/run.md"
status="$workers/run.status"
# A Vietnamese title with combining marks, CJK and an emoji, and long commands.
title='Sửa lỗi thanh toán 中文標題 🚀 with a long ASCII tail that never fits a narrow pane'
cat >"$log" <<'EVENTS'
{"type":"item.completed","item":{"type":"agent_message","text":"Kiểm tra cấu hình → 設定を確認 before the change, a long message that runs past any pane"}}
{"type":"item.completed","item":{"type":"command_execution","command":"make test TARGET=very/long/path/to/some/test/suite/that/keeps/going/and/going","exit_code":0,"aggregated_output":"Tests passed: 128 ✓ in 3.2s, all green, and a long tail of output text"}}
{"type":"item.completed","item":{"type":"command_execution","command":"false","exit_code":1}}
{"type":"item.completed","item":{"type":"file_change","changes":[{"path":"src/very/long/directory/structure/file_with_a_long_name.py"}]}}
{"type":"turn.completed","usage":{"input_tokens":123456,"cached_input_tokens":100000,"output_tokens":4321}}
EVENTS
printf 'Done: thêm kiểm tra ✓ — 完成 🎉 and a report line that is much longer than a narrow terminal pane\nSecond line\n' >"$report"
write_status() {
  printf 'worker=dev-mon-ü\nengine=codex\nprofile=high\nrole=dev\ntitle=%s\ntask=t-123\nstate=%s\npid=%s\nstarted=1\n%slog=%s\nreport=%s\nworktree=%s\nrequested_model=opencode-go/deepseek-v4-pro\nmodel_source=flag\nactual_model=unknown\nmodel_tier=balanced\n' \
    "$title" "$1" "$2" "$3" "$log" "$report" "$tmp" >"$status"
}
write_status completed '' 'finished=4000
exit=0
'
printf 'worker=w2\nengine=claude\nrole=tester\ntitle=短\nstate=failed\nreason=tests failed\nexit=1\nstarted=1\nfinished=2\nlog=%s\n' "$log" >"$workers/run2.status"
# Stub squad for the indexed --all path (same shape as squad run list --json).
cat >"$tmp/bin/squad" <<'SCRIPT'
#!/usr/bin/env bash
if [[ "$1" == help ]]; then echo '  squad run list'; exit; fi
jq -n --arg log "$TEST_LOG" --arg title "$TEST_TITLE" '[{worker_id:"dev-mon-ü",engine:"codex",state:"completed",details:{role:"dev",started:"1",finished:"2",log:$log,title:$title,profile:"high",requested_model:"m",model_source:"flag",actual_model:"a",model_tier:"balanced"},metrics:{calls:2,tokens_in:123456,tokens_out:4321}}]'
SCRIPT
chmod +x "$tmp/bin/squad"
export TEST_LOG="$log" TEST_TITLE="$title"
indexed=0
command -v jq >/dev/null 2>&1 && indexed=1

manifest="$tmp/manifest"
: >"$manifest"
runs=0
# run <name> <columns> <term> <lang> <no_color> <ascii-expected> <dumb> -- monitor args
run() {
  local name="$1" columns="$2" term="$3" lang="$4" no_color="$5" ascii="$6" dumb="$7" out
  shift 8
  out="$tmp/out/$runs-$name"
  runs=$(( runs + 1 ))
  if ! env ${term:+TERM="$term"} LANG="$lang" LC_ALL="$lang" ${no_color:+NO_COLOR="$no_color"} COLUMNS="$columns" \
    SQUAD_WORKER_PANE_HOLD=0 "$@" >"$out" 2>"$out.err" </dev/null; then
    echo "FAIL: exit status: $name TERM=$term LANG=$lang NO_COLOR=$no_color COLUMNS=$columns" >&2
    cat "$out.err" >&2
    exit 1
  fi
  if [[ -s "$out.err" ]]; then
    echo "FAIL: stderr output: $name TERM=$term LANG=$lang COLUMNS=$columns" >&2
    cat "$out.err" >&2
    exit 1
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$out" "$columns" "$ascii" "${no_color:+1}" "$dumb" \
    "$name TERM=${term:-unset} LANG=$lang NO_COLOR=${no_color:-} COLUMNS=$columns" >>"$manifest"
}

for term in xterm-256color xterm dumb; do
  dumb=0
  [[ "$term" == dumb ]] && dumb=1
  for lang in "$utf8_locale" C; do
    ascii=0
    [[ "$lang" == C ]] && ascii=1
    for no_color in '' 1; do
      for columns in 20 45 80 120 200; do
        run once "$columns" "$term" "$lang" "$no_color" "$ascii" "$dumb" -- /bin/bash "$monitor" "$status" --once
        run all "$columns" "$term" "$lang" "$no_color" "$ascii" "$dumb" -- \
          env SQUAD_RUST_DISABLE=1 /bin/bash "$monitor" --all "$workers" --once
        if (( indexed == 1 )); then
          run indexed "$columns" "$term" "$lang" "$no_color" "$ascii" "$dumb" -- \
            env PATH="$tmp/bin:$PATH" /bin/bash "$monitor" --all "$workers" --once
        fi
      done
      # The savings label is one line for programs: check the characters, not the width.
      run savings 0 "$term" "$lang" "$no_color" "$ascii" "$dumb" -- env SQUAD_RUST_DISABLE=1 /bin/bash "$monitor" --savings "$tmp" --text
      run savings-json 0 "$term" "$lang" "$no_color" "$ascii" "$dumb" -- env SQUAD_RUST_DISABLE=1 /bin/bash "$monitor" --savings "$tmp"
    done
  done
done
# SQUAD_ASCII=1 forces ASCII under a UTF-8 locale; TERM unset behaves like dumb.
run ascii-forced 45 xterm-256color "$utf8_locale" '' 1 0 -- env SQUAD_ASCII=1 /bin/bash "$monitor" "$status" --once
run term-unset 45 '' "$utf8_locale" '' 0 1 -- env -u TERM /bin/bash "$monitor" "$status" --once

# Live output on a pseudo-terminal: a running worker whose process ends, so the
# status line is drawn, then the run turns "lost" and the monitor exits.
pty_run() {
  local name="$1" columns="$2" term="$3" lang="$4" no_color="$5" ascii="$6" dumb="$7" out command
  out="$tmp/out/$runs-$name"
  runs=$(( runs + 1 ))
  sleep 2 &
  sleeper=$!
  write_status running "$sleeper" ''
  command="env TERM=$term LANG=$lang LC_ALL=$lang ${no_color:+NO_COLOR=$no_color} COLUMNS=$columns SQUAD_WORKER_PANE_HOLD=0 /bin/bash $monitor $status"
  in_pty "$out" "$command" || true
  wait "$sleeper" 2>/dev/null || true
  sleeper=""
  grep -q 'LOST' "$out" || { echo "FAIL: live monitor did not finish: $name TERM=$term" >&2; cat "$out" >&2; exit 1; }
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$out" "$columns" "$ascii" "${no_color:+1}" "$dumb" \
    "$name TERM=$term LANG=$lang NO_COLOR=${no_color:-} COLUMNS=$columns" >>"$manifest"
}
# in_pty <transcript> <command>: runs a shell command on a pseudo-terminal.
in_pty() {
  if script --version >/dev/null 2>&1; then
    script -q -c "$2" "$1" </dev/null >/dev/null 2>&1
  else
    script -q "$1" bash -c "$2" </dev/null >/dev/null 2>&1
  fi
}
if ! command -v script >/dev/null 2>&1 || ! in_pty "$tmp/pty-probe" true; then
  echo 'SKIP: live pseudo-terminal checks (script cannot open a pty here)'
else
  for term in xterm-256color dumb; do
    dumb=0
    [[ "$term" == dumb ]] && dumb=1
    for lang in "$utf8_locale" C; do
      ascii=0
      [[ "$lang" == C ]] && ascii=1
      for no_color in '' 1; do
        pty_run live 45 "$term" "$lang" "$no_color" "$ascii" "$dumb"
      done
    done
  done
fi

python3 - "$manifest" <<'PY'
import re, sys, unicodedata

ansi = re.compile(r'\x1b\[[0-9;?]*[A-Za-z]')
sgr = re.compile(r'\x1b\[[0-9;]*m')

def width(text):
    total = 0
    for ch in text:
        if unicodedata.combining(ch) or unicodedata.category(ch) in ('Mn', 'Me', 'Cf'):
            continue
        total += 2 if unicodedata.east_asian_width(ch) in ('W', 'F') else 1
    return total

failures = []
checked = 0
for entry in open(sys.argv[1], encoding='utf-8'):
    path, columns, ascii, no_color, dumb, label = entry.rstrip('\n').split('\t')
    data = open(path, 'rb').read()
    checked += 1
    if not data.strip():
        failures.append(f'{label}: no output')
        continue
    if ascii == '1' and any(b > 127 for b in data):
        failures.append(f'{label}: non-ASCII output')
    if no_color == '1' and sgr.search(data.decode('utf-8', 'replace')):
        failures.append(f'{label}: colour despite NO_COLOR')
    if dumb == '1' and b'\x1b' in data:
        failures.append(f'{label}: escape sequence on a dumb terminal')
    try:
        text = data.decode('utf-8')
    except UnicodeDecodeError:
        failures.append(f'{label}: invalid UTF-8 (a character was cut)')
        continue
    if '�' in text:
        failures.append(f'{label}: replacement character in output')
    if int(columns) > 0:
        for line in re.split(r'\r\n|\n|\r', ansi.sub('', text)):
            if width(line) > int(columns):
                failures.append(f'{label}: {width(line)} > {columns}: {line!r}')
                break
for failure in failures:
    print('FAIL:', failure, file=sys.stderr)
if failures:
    sys.exit(1)
print(f'checked {checked} monitor outputs')
PY

# The table keeps every column when the pane is wide enough, and the task fits.
frame="$(LANG="$utf8_locale" LC_ALL="$utf8_locale" COLUMNS=200 SQUAD_RUST_DISABLE=1 /bin/bash "$monitor" --all "$workers" --once)"
[[ "$frame" == *WORKER*ENGINE*ROLE*STATE*ELAPSED*CALLS*TOKENS*TASK* ]] || { echo 'FAIL: wide table lost columns' >&2; exit 1; }
frame="$(LANG="$utf8_locale" LC_ALL="$utf8_locale" COLUMNS=45 SQUAD_RUST_DISABLE=1 /bin/bash "$monitor" --all "$workers" --once)"
[[ "$frame" == *WORKER*STATE* && "$frame" != *ROLE* && "$frame" != *CALLS* ]] || { echo 'FAIL: narrow table kept low-priority columns' >&2; exit 1; }
frame="$(LANG=C LC_ALL=C COLUMNS=120 /bin/bash "$monitor" "$status" --once)"
[[ "$frame" == *'dev-mon-?'*'| codex (high) | role dev'* && "$frame" == *'v make test'* && "$frame" == *'x false'* ]] || {
  echo 'FAIL: ASCII glyphs' >&2; printf '%s\n' "$frame" >&2; exit 1; }

# Without COLUMNS or a tput that knows the width, the monitor assumes an
# 80-column pane, and no line is wider than that.
mkdir -p "$tmp/nott"
printf '#!/usr/bin/env bash\nexit 1\n' >"$tmp/nott/tput"
chmod +x "$tmp/nott/tput"
frame="$(PATH="$tmp/nott:$PATH" env -u COLUMNS TERM=dumb SQUAD_RUST_DISABLE=1 /bin/bash "$monitor" "$status" --once)"
wide="$(printf '%s\n' "$frame" | python3 -c '
import sys, unicodedata

def width(text):
    total = 0
    for ch in text:
        if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
            continue
        total += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return total

for line in sys.stdin.read().splitlines():
    if width(line) > 79:
        print(f"{width(line)}: {line}")
        break
')"
[[ -z "$wide" ]] || { echo "FAIL: default pane width is not 80 ($wide)" >&2; exit 1; }

# The linger countdown redraws on one line (\r\033[K, no newline per second,
# nothing wider than the pane) and ends with the line cleared.
write_status completed '' 'finished=4000
exit=0
'
countdown_out="$tmp/countdown.out"
(
  inner="stty cols 40 rows 40; unset COLUMNS; exec \"\$MONITOR_PATH\" \"\$STATUS_PATH\""
  if [[ "$(uname -s)" == Darwin ]]; then
    SQUAD_WORKER_PANE_LINGER=3 TERM=xterm-256color MONITOR_PATH="$monitor" STATUS_PATH="$status" script -q /dev/null bash -c "$inner" </dev/null
  else
    SQUAD_WORKER_PANE_LINGER=3 TERM=xterm-256color MONITOR_PATH="$monitor" STATUS_PATH="$status" script -qc "$inner" /dev/null </dev/null
  fi
) >"$countdown_out" 2>/dev/null || true
if grep -q 'Closing in' "$countdown_out"; then
  python3 - "$countdown_out" <<'PY' || { echo 'FAIL: the countdown must redraw on one line within the pane width' >&2; exit 1; }
import re, sys
raw = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
tail = raw[raw.index("Closing in"):]
if "\n" in tail.rstrip("\r\n").replace("\x1b[K", ""):
    sys.exit(1)
if raw.count("\r\x1b[K") < 2:
    sys.exit(1)
for part in re.split(r"\r\x1b\[K", tail):
    text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", part)
    if len(text) > 39:
        sys.exit(1)
PY
else
  echo 'SKIP: could not allocate a pty; countdown test not run'
fi
echo 'PASS: worker monitor fits every terminal'
