#!/usr/bin/env bash
set -euo pipefail

orig_args=("$@")

source_file="${BASH_SOURCE[0]:-$0}"
while [[ -L "$source_file" ]]; do
  source_dir="$(cd -P "$(dirname "$source_file")" && pwd)"
  link_target="$(readlink "$source_file")"
  if [[ "$link_target" == /* ]]; then
    source_file="$link_target"
  else
    source_file="$source_dir/$link_target"
  fi
done
script_dir="$(cd -P "$(dirname "$source_file")" && pwd)"
script_path="$script_dir/$(basename "$source_file")"
source "$script_dir/lib/squad-platform.sh"
if [[ -f "$script_dir/lib/squad-cost.sh" ]]; then
  # shellcheck source=lib/squad-cost.sh
  source "$script_dir/lib/squad-cost.sh"
fi

saved_tty=""
reloading_on_hup=0
orca_self_closed=0
reload_on_hup() {
  [[ -z "$saved_tty" ]] || stty "$saved_tty" 2>/dev/null || true
  if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
    printf '\033[?2026l\033[?25h\033[0m\033[H\033[2J'
  fi
  export SQUAD_ORCHESTRATION_REEXEC=1
  reloading_on_hup=1
  exec bash "$script_path" ${orig_args[@]+"${orig_args[@]}"}
}

# Substring and width work count characters, not bytes, only in a UTF-8 locale, and bracket
# ranges compare code points only with LC_COLLATE=C (macOS collation folds fullwidth letters
# onto ASCII). A pane started by herdr, tmux or Ghostty can have LANG unset or LC_ALL=C: pick a
# UTF-8 locale that `locale -a` lists, and keep the current one when none is found. LC_ALL is
# unset because it would override LC_COLLATE.
use_utf8_locale() {
  local cur="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" cand="" found="" avail
  case "$cur" in
    *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) found="$cur" ;;
    *)
      avail="$(locale -a 2>/dev/null || true)"
      for cand in C.UTF-8 en_US.UTF-8 en_US.utf8 C.utf8; do
        if [[ $'\n'"$avail"$'\n' == *$'\n'"$cand"$'\n'* ]]; then
          found="$cand"
          break
        fi
      done
      ;;
  esac
  [[ -n "$found" ]] || return 1
  unset LC_ALL
  export LC_CTYPE="$found" LC_COLLATE=C
}

# ASCII glyphs (box +-|, spinner |/-\, checks v/x, arrows ^/v, bars # and .) replace the
# Unicode ones on output when SQUAD_ASCII=1 or when no UTF-8 locale exists. LANG=C alone keeps
# Unicode: panes started with LC_ALL=C usually still render it. SQUAD_ASCII=0 keeps Unicode.
ascii_glyphs=0
use_utf8_locale || ascii_glyphs=1
case "${SQUAD_ASCII:-}" in
  1) ascii_glyphs=1 ;;
  0) ascii_glyphs=0 ;;
esac
# TERM=dumb or unset: no colour, no cursor addressing, frames printed one after another.
dumb_term=0
[[ "${TERM:-dumb}" != dumb ]] || dumb_term=1

# Environment variables:
#   SQUAD_ORCHESTRATION_LIVE=1    Keep live loop running even when stdout is not a TTY (for tests)

usage() {
  cat <<'EOF'
Usage: squad-orchestration.sh [--once] [--since EPOCH] [--layout LAYOUT] [--root ID] [--flow-filter MODE] [--theme MODE] [--all-managers] [--focus] [WORKERS_DIR]

Live terminal orchestration view showing manager and worker flow.

  --once               Render one frame without escape codes and exit
  --since EPOCH        Show runs started at or after EPOCH (default: $SQUAD_DEVKIT_SESSION_START or 0)
  --layout LAYOUT      Layout to render: list, graph, g2, cards, pipeline, or tree (default: $SQUAD_ORCHESTRATION_LAYOUT or g2)
  --root ID            Start zoomed into sub-manager ID (Esc disabled)
  --flow-filter MODE   Flow filter: all, questions, or failures (default: $SQUAD_ORCHESTRATION_FLOW_FILTER or all)
  --theme MODE         Seasonal theme: auto (Dec on), christmas, or off (default: $SQUAD_THEME or auto)
  --all-managers       Show every manager grouped by manager
  --focus              Show the main lane and waiting group
  -h, --help           Show this help

Interactive keys:
  o / g / w / c / t / Tab      Switch layout; p pins, f focuses, h expands history
  v                    Cycle Flow filter (all -> questions -> failures)
  e                    Toggle expanding '+N earlier' worker rows
  x                    Toggle Christmas decorations
  1-9 / z / Esc        Zoom into sub-manager / cycle / unzoom
  j/k or arrows        Select worker; i details; Esc back
  d/r/s/m              Diff / report / stop (y/n) / monitor split
  q                    Quit

Environment:
  SQUAD_ORCHESTRATION_LIVE=1  Keep live loop running even when stdout is not a TTY (for tests)
  SQUAD_THEME=auto|christmas|off  Seasonal decoration mode (default: auto, active in December)
EOF
}

once=0
since="${SQUAD_DEVKIT_SESSION_START:-0}"
layout="${SQUAD_ORCHESTRATION_LAYOUT:-g2}"
flow_filter="${SQUAD_ORCHESTRATION_FLOW_FILTER:-all}"
theme_mode="${SQUAD_THEME:-auto}"
xmas_enabled=0
XMAS_STRIP=()
XMAS_CACHE_KEY=""
XMAS_PLAIN_ROWS=()
XMAS_ROW_SAFE=()
XMAS_ROW_DW=()
XMAS_SNOW_COLS=0
XMAS_SNOW_ROWS=0
expand_earlier=0
[[ "${SQUAD_ORCHESTRATION_EXPAND:-0}" == "1" ]] && expand_earlier=1
locked_root=""
zoom_target=""
all_managers=0
focus=0
history_expanded=0
history_open=0
LIST_WORKER_ORDER=()
LIST_ROW1=""
LIST_ROW2=""
workers_dir=""

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --once)
      once=1
      ;;
    --all-managers)
      all_managers=1
      ;;
    --focus)
      focus=1
      ;;
    --since)
      if (( $# < 2 )); then
        echo "Option --since requires an argument" >&2
        exit 2
      fi
      since="$2"
      shift
      ;;
    --since=*)
      since="${1#*=}"
      ;;
    --layout)
      if (( $# < 2 )); then
        echo "Option --layout requires an argument" >&2
        exit 2
      fi
      layout="$2"
      shift
      ;;
    --layout=*)
      layout="${1#*=}"
      ;;
    --root)
      if (( $# < 2 )) || [[ -z "$2" ]]; then
        echo "Option --root requires an argument" >&2
        exit 2
      fi
      locked_root="$2"
      zoom_target="$2"
      shift
      ;;
    --root=*)
      locked_root="${1#*=}"
      if [[ -z "$locked_root" ]]; then
        echo "Option --root requires an argument" >&2
        exit 2
      fi
      zoom_target="$locked_root"
      ;;
    --flow-filter)
      if (( $# < 2 )); then
        echo "Option --flow-filter requires an argument" >&2
        exit 2
      fi
      flow_filter="$2"
      shift
      ;;
    --flow-filter=*)
      flow_filter="${1#*=}"
      ;;
    --theme)
      if (( $# < 2 )); then
        echo "Option --theme requires an argument" >&2
        exit 2
      fi
      theme_mode="$2"
      shift
      ;;
    --theme=*)
      theme_mode="${1#*=}"
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
    *)
      if [[ -z "$workers_dir" ]]; then
        workers_dir="$1"
      else
        echo "Unexpected argument: $1" >&2
        exit 2
      fi
      ;;
  esac
  shift
done

if (( once == 0 )) && { [[ -t 1 ]] || [[ "${SQUAD_ORCHESTRATION_LIVE:-0}" == 1 ]]; }; then
  trap reload_on_hup HUP
fi

case "$layout" in
  list|graph|g2|cards|pipeline|tree) ;;
  *)
    echo "Invalid layout: $layout (expected list, tree, graph, g2, cards, or pipeline)" >&2
    exit 2
    ;;
esac

case "$flow_filter" in
  all|questions|failures) ;;
  *)
    echo "Invalid flow filter: $flow_filter (expected all, questions, or failures)" >&2
    exit 2
    ;;
esac

resolve_xmas_enabled() {
  case "${theme_mode:-auto}" in
    christmas|CHRISTMAS|xmas|XMAS|on|ON|1)
      xmas_enabled=1
      ;;
    off|OFF|none|NONE|0)
      xmas_enabled=0
      ;;
    auto|AUTO|"")
      if (( dumb_term == 0 )) && [[ -t 1 ]]; then
        local m="${SQUAD_THEME_MONTH:-$(date +%m)}"
        m="${m#0}"
        if [[ "$m" == "12" ]]; then
          xmas_enabled=1
        else
          xmas_enabled=0
        fi
      else
        xmas_enabled=0
      fi
      ;;
    *)
      echo "Invalid theme: $theme_mode (expected auto, christmas, or off)" >&2
      exit 2
      ;;
  esac
}
resolve_xmas_enabled

if [[ -z "$workers_dir" ]]; then
  workers_dir=".squad/workers"
fi

# Determine colour and animation flags once.
use_color=0
if [[ -n "${NO_COLOR:-}" ]]; then
  use_color=0
elif [[ "${SQUAD_ORCHESTRATION_FORCE_COLOR:-}" == "1" ]]; then
  use_color=1
elif (( dumb_term == 0 )) && [[ -t 1 ]] && (( once == 0 )); then
  use_color=1
fi

use_anim=0
if (( use_color == 1 )) && [[ "${SQUAD_ORCHESTRATION_ANIMATE:-1}" != "0" ]]; then
  use_anim=1
fi

# Define colour tokens once (256-colour when tput colors >= 256, else 8-colour; empty when disabled).
bold="" dim="" reverse="" reset=""
c_manager="" c_running="" c_running_bright="" c_completed="" c_failed=""
c_asking="" c_stale="" c_stopped="" c_brief="" c_answer="" c_question="" c_done=""
c_xmas_red="" c_xmas_green="" c_xmas_gold="" c_xmas_snow=""

if (( use_color == 1 )); then
  num_colors=8
  tc="$(tput colors 2>/dev/null </dev/tty || tput colors 2>/dev/null || echo 8)"
  if [[ "$tc" =~ ^[0-9]+$ ]] && (( tc >= 256 )); then
    num_colors=256
  elif [[ "${TERM:-}" == *256color* ]]; then
    num_colors=256
  fi
  bold=$'\033[1m'
  dim=$'\033[2m'
  reverse=$'\033[7m'
  reset=$'\033[0m'
  if (( num_colors >= 256 )); then
    c_manager=$'\033[1;38;5;171m'
    c_running=$'\033[38;5;220m'
    c_running_bright=$'\033[1;38;5;226m'
    c_completed=$'\033[38;5;78m'
    c_failed=$'\033[38;5;203m'
    c_asking=$'\033[38;5;81m'
    c_stale=$'\033[38;5;208m'
    c_stopped=$'\033[38;5;245m'
    c_brief=$'\033[38;5;75m'
    c_answer=$'\033[38;5;171m'
    c_question=$'\033[38;5;81m'
    c_done=$'\033[38;5;78m'
    c_xmas_red=$'\033[1;38;5;196m'
    c_xmas_green=$'\033[1;38;5;40m'
    c_xmas_gold=$'\033[1;38;5;220m'
    c_xmas_snow=$'\033[38;5;195m'
  else
    c_manager=$'\033[1;35m'
    c_running=$'\033[33m'
    c_running_bright=$'\033[1;33m'
    c_completed=$'\033[32m'
    c_failed=$'\033[31m'
    c_asking=$'\033[36m'
    c_stale=$'\033[1;31m'
    c_stopped=$'\033[90m'
    c_brief=$'\033[34m'
    c_answer=$'\033[35m'
    c_question=$'\033[36m'
    c_done=$'\033[32m'
    c_xmas_red=$'\033[1;31m'
    c_xmas_green=$'\033[1;32m'
    c_xmas_gold=$'\033[1;33m'
    c_xmas_snow=$'\033[37m'
  fi
fi

SPINNER_GLYPHS=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
ELLIPSIS="…"
if (( ascii_glyphs == 1 )); then
  SPINNER_GLYPHS=('|' '/' '-' '\')
  ELLIPSIS="..."
fi
# Truncation marker that fits in MAX columns (REPLY), its width in ELL_W.
ellipsis_for() {
  if (( ${#ELLIPSIS} <= $1 )); then REPLY="$ELLIPSIS"; else REPLY="${ELLIPSIS:0:$1}"; fi
  ELL_W=${#REPLY}
}

# ascii_frame TEXT: TEXT with every glyph mapped to one ASCII column (REPLY), so widths that
# were measured on the Unicode text still hold. Unknown wide characters become "??", zero
# width ones vanish and any other non-ASCII character becomes "?".
ascii_frame() {
  local s="$1"
  if [[ "$s" != *[^$'\001'-$'\177']* ]]; then REPLY="$s"; return; fi
  s="${s//[─═]/-}"; s="${s//[│║]/|}"
  s="${s//[┌┐└┘╔╗╚╝╭╮╰╯├┤┬┴┼]/+}"
  s="${s//✓/v}"; s="${s//[✗×]/x}"; s="${s//[●◆•]/*}"; s="${s//○/o}"; s="${s//■/#}"
  s="${s//[▶▸›→↳]/>}"; s="${s//[◀⏎]/<}"; s="${s//▲/^}"; s="${s//▼/v}"
  s="${s//·/.}"; s="${s//…/.}"; s="${s//[—–]/-}"; s="${s//⏸/=}"; s="${s//⚠/!}"; s="${s//§/>}"
  s="${s//[❄★]/*}"; s="${s//✦/+}"; s="${s//🎄//\\}"; s="${s//🦌/>o}"; s="${s//🎅/:D}"; s="${s//🛷/==}"
  local slash='/' backslash='\'
  s="${s//[⠋⠼]/|}"; s="${s//[⠙⠴]/$slash}"; s="${s//[⠹⠦⠇]/-}"; s="${s//[⠸⠧⠏]/$backslash}"
  if [[ "$s" == *[^$'\001'-$'\177']* ]]; then
    # shellcheck disable=SC2295 # the class variables are glob patterns on purpose
    s="${s//$DW_ZERO/}"; s="${s//$DW_WIDE/??}"; s="${s//[^$'\001'-$'\177']/?}"
  fi
  REPLY="$s"
}

# Pre-build padding buffers to avoid per-cell subshells.
printf -v SPACES_PAD '%*s' 300 ''
DASHES_PAD="${SPACES_PAD// /─}"
DOUBLE_DASHES_PAD="${SPACES_PAD// /═}"

ensure_pad_len() {
  local need="$1"
  while (( ${#SPACES_PAD} < need )); do
    SPACES_PAD="${SPACES_PAD}${SPACES_PAD}"
    DASHES_PAD="${DASHES_PAD}${DASHES_PAD}"
    DOUBLE_DASHES_PAD="${DOUBLE_DASHES_PAD}${DOUBLE_DASHES_PAD}"
  done
}

terminal_columns() {
  local columns="${COLUMNS:-${ORCH_COLUMNS:-}}"
  if [[ -z "$columns" ]]; then
    local sz=""
    if [[ -t 1 ]] || (( once == 0 )); then
      if [[ -t 0 ]]; then
        sz="$(stty size 2>/dev/null || true)"
      fi
      if [[ -z "$sz" && -t 1 ]]; then
        exec 3>&1
        sz="$(stty size <&3 2>/dev/null || true)"
        exec 3>&-
      fi
      if [[ -z "$sz" ]]; then
        sz="$(stty size 2>/dev/null </dev/tty || true)"
      fi
    fi
    if [[ "$sz" =~ ^[0-9]+[[:space:]]+([0-9]+)$ ]]; then
      columns="${BASH_REMATCH[1]}"
    elif [[ -t 1 ]] || (( once == 0 )); then
      columns="$(tput cols 2>/dev/null </dev/tty || tput cols 2>/dev/null || echo 80)"
    else
      columns="$(tput cols 2>/dev/null || echo 80)"
    fi
    [[ "$columns" =~ ^[0-9]+$ ]] && (( columns > 20 )) || columns=80
  fi
  [[ "$columns" =~ ^[0-9]+$ ]] && (( columns > 0 )) || columns=80
  ORCH_COLUMNS="$columns"
  REPLY="$columns"
}

terminal_lines() {
  local lines="${LINES:-${ORCH_LINES:-}}"
  if [[ -z "$lines" ]]; then
    local sz=""
    if [[ -t 1 ]] || (( once == 0 )); then
      if [[ -t 0 ]]; then
        sz="$(stty size 2>/dev/null || true)"
      fi
      if [[ -z "$sz" && -t 1 ]]; then
        exec 3>&1
        sz="$(stty size <&3 2>/dev/null || true)"
        exec 3>&-
      fi
      if [[ -z "$sz" ]]; then
        sz="$(stty size 2>/dev/null </dev/tty || true)"
      fi
    fi
    if [[ "$sz" =~ ^([0-9]+)[[:space:]]+[0-9]+$ ]]; then
      lines="${BASH_REMATCH[1]}"
    elif [[ -t 1 && "${TERM:-dumb}" != "dumb" ]]; then
      lines="$(tput lines 2>/dev/null </dev/tty || tput lines 2>/dev/null || echo 40)"
    else
      lines=40
    fi
    [[ "$lines" =~ ^[0-9]+$ ]] && (( lines > 0 )) || lines=40
  fi
  [[ "$lines" =~ ^[0-9]+$ ]] && (( lines > 0 )) || lines=40
  ORCH_LINES="$lines"
  REPLY="$lines"
}

# Text that comes from logs, status files or messages can hold anything. Strip ANSI
# CSI/OSC sequences, turn CR/tab/newline into spaces and drop the other control
# characters, so it can never move the cursor or erase part of the frame.
SANITIZE_ANSI_RE=$'\033(\\][^\a\033]*(\a|\033\\\\)|\\[[0-9:;<=>?]*[ -/]*[@-~])'
SGR_RE=$'^\033\\[[0-9;:]*m'
sanitize_text() {
  local s="$1"
  if [[ "$s" != *[[:cntrl:]]* ]]; then
    REPLY="$s"
    return
  fi
  while [[ "$s" =~ $SANITIZE_ANSI_RE ]]; do
    s="${s/"${BASH_REMATCH[0]}"/ }"
  done
  s="${s//$'\r'/ }"
  s="${s//$'\t'/ }"
  s="${s//$'\n'/ }"
  REPLY="${s//[[:cntrl:]]/}"
}

# Bracket expressions (UTF-8 bytes, built from the code point ranges below; they work as
# globs because the locale is UTF-8 with LC_COLLATE=C). DW_ZERO is zero columns wide:
# 0300-036F combining marks, 200B-200D zero-width space and joiners, FE0F variation selector.
# DW_WIDE is two columns: 1100-115F, 2E80-A4CF, AC00-D7A3, F900-FAFF, FE30-FE4F, FF00-FF60,
# FFE0-FFE6 (CJK, Hangul, fullwidth forms), 1F300-1FAFF (emoji) and the emoji-presentation
# symbols below 2C00 (231A-231B 23E9-23EC 23F0 23F3 25FD-25FE 2614-2615 2648-2653 267F 2693 26A1
# 26AA-26AB 26BD-26BE 26C4-26C5 26CE 26D4 26EA 26F2-26F3 26F5 26FA 26FD 2705 270A-270B 2728 274C
# 274E 2753-2755 2757 2795-2797 27B0 27BF 2B1B-2B1C 2B50 2B55).
DW_ZERO=$'[\xcc\x80-\xcd\xaf\xe2\x80\x8b-\xe2\x80\x8d\xef\xb8\x8f]'
DW_WIDE=$'[\xe1\x84\x80-\xe1\x85\x9f\xe2\x8c\x9a-\xe2\x8c\x9b\xe2\x8f\xa9-\xe2\x8f\xac\xe2\x8f\xb0\xe2\x8f\xb3\xe2\x97\xbd-\xe2\x97\xbe\xe2\x98\x94-\xe2\x98\x95\xe2\x99\x88-\xe2\x99\x93\xe2\x99\xbf\xe2\x9a\x93\xe2\x9a\xa1\xe2\x9a\xaa-\xe2\x9a\xab\xe2\x9a\xbd-\xe2\x9a\xbe\xe2\x9b\x84-\xe2\x9b\x85\xe2\x9b\x8e\xe2\x9b\x94\xe2\x9b\xaa\xe2\x9b\xb2-\xe2\x9b\xb3\xe2\x9b\xb5\xe2\x9b\xba\xe2\x9b\xbd\xe2\x9c\x85\xe2\x9c\x8a-\xe2\x9c\x8b\xe2\x9c\xa8\xe2\x9d\x8c\xe2\x9d\x8e\xe2\x9d\x93-\xe2\x9d\x95\xe2\x9d\x97\xe2\x9e\x95-\xe2\x9e\x97\xe2\x9e\xb0\xe2\x9e\xbf\xe2\xac\x9b-\xe2\xac\x9c\xe2\xad\x90\xe2\xad\x95\xe2\xba\x80-\xea\x93\x8f\xea\xb0\x80-\xed\x9e\xa3\xef\xa4\x80-\xef\xab\xbf\xef\xb8\xb0-\xef\xb9\x8f\xef\xbc\x80-\xef\xbd\xa0\xef\xbf\xa0-\xef\xbf\xa6\xf0\x9f\x8c\x80-\xf0\x9f\xab\xbf]'
DW_ODD="${DW_ZERO%]}${DW_WIDE#[}"

# Display width in terminal columns of a string: sets DW. Strings without any
# zero or double width character (the common case) cost a single pattern test.
char_width() {
  # shellcheck disable=SC2254 # the class variables are glob patterns on purpose
  case "$1" in
    $DW_ZERO) CW=0 ;;
    $DW_WIDE) CW=2 ;;
    *) CW=1 ;;
  esac
}

display_width() {
  local s="$1"
  if [[ "$s" != *$DW_ODD* ]]; then
    DW=${#s}
    return
  fi
  local i n=${#s} w=0
  for (( i = 0; i < n; i++ )); do
    char_width "${s:i:1}"
    w=$(( w + CW ))
  done
  DW=$w
}

# cut_cols TEXT MAX: longest prefix of TEXT at most MAX columns wide (REPLY), its width in DW.
cut_cols() {
  local s="$1" max_w="$2"
  display_width "$s"
  if (( DW <= max_w )); then
    REPLY="$s"
  elif [[ "$s" != *$DW_ODD* ]]; then
    REPLY="${s:0:max_w}"
    DW=${#REPLY}
  else
    local i=0 n=${#s} w=0
    while (( i < n )); do
      char_width "${s:i:1}"
      (( w + CW <= max_w )) || break
      w=$(( w + CW ))
      i=$(( i + 1 ))
    done
    REPLY="${s:0:i}"
    DW=$w
  fi
}

pad_str() {
  sanitize_text "$1"
  local s="$REPLY" w="$2"
  display_width "$s"
  if (( DW < w )); then
    REPLY="${s}${SPACES_PAD:0:$(( w - DW ))}"
  else
    REPLY="$s"
  fi
}

trunc_str() {
  sanitize_text "$1"
  local s="$REPLY" max_w="$2"
  display_width "$s"
  if (( DW > max_w )); then
    if (( max_w > 0 )); then
      ellipsis_for $(( max_w > 1 ? max_w - 1 : 1 ))
      local ell="$REPLY"
      cut_cols "$s" $(( max_w - ELL_W ))
      REPLY="${REPLY}${ell}"
    else
      REPLY=""
    fi
  else
    REPLY="$s"
  fi
}

center_str() {
  sanitize_text "$1"
  local s="$REPLY" w="$2"
  display_width "$s"
  if (( DW >= w )); then
    cut_cols "$s" "$w"
    display_width "$REPLY"
    REPLY="${REPLY}${SPACES_PAD:0:$(( w - DW ))}"
  else
    local lp=$(( (w - DW) / 2 ))
    local rp=$(( w - DW - lp ))
    REPLY="${SPACES_PAD:0:$lp}${s}${SPACES_PAD:0:$rp}"
  fi
}

# clamp_line LINE COLS: LINE cut to COLS columns (REPLY). SGR colour codes are passed
# through as zero width, @@SPIN@@ counts as one column, any other ESC is dropped.
clamp_line() {
  local orig="$1" cols="$2" line rest pre seq res="" w=0 cut=0
  if [[ "$orig" == @@LIST_ROW_*@@ ]]; then REPLY="$orig"; return; fi
  line="${orig//@@ASK_CLR@@/}"
  if [[ "$line" != *$'\033'* ]]; then
    line="${line//@@SPIN@@/•}"
    display_width "$line"
    if (( DW <= cols )); then
      REPLY="$orig"
    else
      ellipsis_for $(( cols > 1 ? cols - 1 : 1 ))
      local ell="$REPLY"
      cut_cols "$line" $(( cols - ELL_W ))
      REPLY="${REPLY}${ell}"
    fi
    return
  fi
  rest="$line"
  while [[ -n "$rest" ]]; do
    if [[ "$rest" == $'\033'* ]]; then
      if [[ "$rest" =~ $SGR_RE ]]; then
        seq="${BASH_REMATCH[0]}"
        res+="$seq"
        rest="${rest#"$seq"}"
      else
        rest="${rest#?}"
      fi
      continue
    fi
    pre="${rest%%$'\033'*}"
    rest="${rest#"$pre"}"
    (( cut == 0 )) || continue
    pre="${pre//@@SPIN@@/•}"
    display_width "$pre"
    if (( w + DW <= cols )); then
      res+="$pre"
      w=$(( w + DW ))
    else
      ellipsis_for $(( cols - w > 1 ? cols - w - 1 : 1 ))
      local ell="$REPLY"
      cut_cols "$pre" $(( cols - w - ELL_W ))
      res+="${REPLY}${ell}"
      cut=1
    fi
  done
  if (( cut == 1 )); then REPLY="$res"; else REPLY="$orig"; fi
}

# clamp_frame FRAME COLS ROWS: every line at most COLS wide, at most ROWS lines (REPLY).
# Optional arguments reuse the first N width-clamped rows and limit new width work.
# Extra rows are dropped from the middle with a "+N more" row; the header and the
# last row (footer) stay.
clamp_frame() {
  local frame="$1" cols="$2" rows="$3" preclamped="${4:-0}" width_limit="${5:-2147483647}" line out="" n i
  local frame_lines=()
  frame="${frame%$'\n'}"
  while IFS= read -r line || [[ -n "$line" ]]; do
    frame_lines[${#frame_lines[@]}]="$line"
  done <<<"$frame"
  n=${#frame_lines[@]}
  CLAMP_ROWS=$n
  if (( rows >= 3 && n > rows )); then
    local head=$(( rows - 2 ))
    frame_lines=("${frame_lines[@]:0:head}" "  +$(( n - head - 1 )) more" "${frame_lines[$(( n - 1 ))]}")
    n=${#frame_lines[@]}
    (( preclamped <= head )) || preclamped=$head
  fi
  for (( i = 0; i < n; i++ )); do
    if (( i < preclamped || i >= width_limit )); then REPLY="${frame_lines[$i]}"; else
      clamp_line "${frame_lines[$i]}" "$cols"
    fi
    out+="${REPLY}"$'\n'
  done
  REPLY="$out"
}

box_cell() {
  local text="$1" inner_w="$2" content_w="$3"
  trunc_str "$text" "$content_w"
  pad_str "$REPLY" "$content_w"
  if (( inner_w > content_w + 1 )); then
    REPLY=" ${REPLY} "
  else
    REPLY=" ${REPLY}"
  fi
}

fmt_human_count() {
  local value="${1:-0}"
  if (( value >= 1000000 )); then
    REPLY="$(( value / 1000000 )).$(( value % 1000000 / 100000 ))M"
  elif (( value >= 1000 )); then
    REPLY="$(( value / 1000 ))k"
  else
    REPLY="$value"
  fi
}

fmt_elapsed() {
  local seconds="$1"
  (( seconds >= 0 )) || seconds=0
  if (( seconds < 60 )); then
    REPLY="${seconds}s"
  elif (( seconds < 3600 )); then
    printf -v REPLY '%dm%02ds' $((seconds / 60)) $((seconds % 60))
  else
    printf -v REPLY '%dh%02dm' $((seconds / 3600)) $((seconds % 3600 / 60))
  fi
}

format_time() {
  local epoch="${1:-0}"
  if [[ -z "$epoch" || "$epoch" -le 0 ]]; then
    printf '00:00'
    return
  fi
  date -r "$epoch" +%H:%M 2>/dev/null || date -d "@$epoch" +%H:%M 2>/dev/null || printf '00:00'
}

rfc3339_to_hhmm() {
  local ts="$1" hours minutes offset sign offset_hours offset_minutes local_zone
  if [[ ! "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T([0-9]{2}):([0-9]{2})(:[0-9]{2})?(\.[0-9]+)?(Z|([+-])([0-9]{2}):?([0-9]{2}))?$ ]]; then
    REPLY="00:00"
    return
  fi
  hours="${BASH_REMATCH[1]}" minutes="${BASH_REMATCH[2]}"
  sign="${BASH_REMATCH[6]}" offset_hours="${BASH_REMATCH[7]}" offset_minutes="${BASH_REMATCH[8]}"
  offset=0
  if [[ -n "$sign" ]]; then
    offset=$((10#$offset_hours * 60 + 10#$offset_minutes))
    [[ "$sign" != "-" ]] || offset=$((-offset))
  fi
  if [[ -z "${ORCH_LOCAL_OFFSET_MINUTES+x}" ]]; then
    # shortcut: uses the current UTC offset, so times from before a DST switch can be off by an hour; upgrade to per-message date conversion if that matters.
    local_zone="$(date +%z)"
    ORCH_LOCAL_OFFSET_MINUTES=$((10#${local_zone:1:2} * 60 + 10#${local_zone:3:2}))
    [[ "${local_zone:0:1}" != "-" ]] || ORCH_LOCAL_OFFSET_MINUTES=$((-ORCH_LOCAL_OFFSET_MINUTES))
  fi
  minutes=$(( (10#$hours * 60 + 10#$minutes - offset + ORCH_LOCAL_OFFSET_MINUTES) % 1440 ))
  (( minutes >= 0 )) || minutes=$((minutes + 1440))
  printf -v REPLY '%02d:%02d' $((minutes / 60)) $((minutes % 60))
}

rfc3339_to_epoch() {
  local ts="$1" ep=""
  if [[ "$ts" =~ ^[0-9]+$ ]]; then
    REPLY="$ts"
    return
  fi
  ep="$(date -d "$ts" +%s 2>/dev/null || true)"
  if [[ -z "$ep" ]]; then
    if [[ "$ts" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})Z$ ]]; then
      ep="$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$ts" "+%s" 2>/dev/null || true)"
    elif [[ "$ts" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})([+-][0-9]{2}):([0-9]{2})$ ]]; then
      local no_colon="${ts%:*}${ts##*:}"
      ep="$(date -j -f "%Y-%m-%dT%H:%M:%S%z" "$no_colon" "+%s" 2>/dev/null || true)"
    fi
  fi
  REPLY="${ep:-0}"
}

fmt_eng_mod() {
  local eng="$1" mod="$2"
  if [[ -n "$eng" && -n "$mod" ]]; then
    REPLY="${eng} · ${mod}"
  elif [[ -n "$eng" ]]; then
    REPLY="$eng"
  elif [[ -n "$mod" ]]; then
    REPLY="$mod"
  else
    REPLY="-"
  fi
}

fmt_short_model() {
  local model="${1:-}" max_w="${2:-14}"
  local m="${model//[[:space:]]/}"
  if [[ -z "$m" ]]; then
    m="default"
  else
    m="${model##*/}"
    if [[ -z "$m" ]]; then
      m="default"
    elif (( ${#m} > max_w )); then
      if [[ "$m" == gemini-* ]]; then
        m="${m#gemini-}"
      elif [[ "$m" == claude-* ]]; then
        m="${m#claude-}"
      elif [[ "$m" == gpt-* ]]; then
        m="${m#gpt-}"
      fi
    fi
  fi
  trunc_str "$m" "$max_w"
}

# Format model + optional tier (fast/balanced/strong, abbreviated only if width forces it) into REPLY.
fmt_model_tier() {
  local raw_model="$1" tier="$2" max_w="$3"
  if [[ -z "$tier" ]]; then
    fmt_short_model "$raw_model" "$max_w"
    return
  fi
  local m="${raw_model//[[:space:]]/}"
  if [[ -z "$m" ]]; then
    m="default"
  else
    m="${raw_model##*/}"
    [[ -n "$m" ]] || m="default"
  fi
  local full="${m} · ${tier}"
  if (( ${#full} <= max_w )); then
    REPLY="$full"
    return
  fi
  if (( max_w >= ${#tier} + 8 )); then
    fmt_short_model "$raw_model" $(( max_w - 3 - ${#tier} ))
    if (( ${#REPLY} + 3 + ${#tier} <= max_w )); then
      REPLY="${REPLY} · ${tier}"
      return
    fi
  fi
  local abbr="$tier"
  case "$tier" in
    fast)     abbr="fst" ;;
    balanced) abbr="bal" ;;
    strong)   abbr="str" ;;
  esac
  if (( max_w >= ${#abbr} + 5 )); then
    fmt_short_model "$raw_model" $(( max_w - 3 - ${#abbr} ))
    if (( ${#REPLY} + 3 + ${#abbr} <= max_w )); then
      REPLY="${REPLY} · ${abbr}"
      return
    fi
  fi
  fmt_short_model "$raw_model" $(( max_w - 1 - ${#abbr} ))
  trunc_str "${REPLY} ${abbr}" "$max_w"
}

WRAP_LINES=()
wrap_text() {
  local text="$1" width="$2" max_lines="${3:-4}"
  WRAP_LINES=()
  if (( width <= 0 )); then
    WRAP_LINES[0]=""
    return
  fi
  text="${text//$'\r'/}"
  text="${text//$'\n'/ }"
  text="${text//$'\t'/ }"
  if (( ${#text} <= width )); then
    WRAP_LINES[0]="$text"
    return
  fi
  while (( ${#text} > width )); do
    if (( max_lines > 0 && ${#WRAP_LINES[@]} + 1 >= max_lines )); then
      trunc_str "$text" "$width"
      WRAP_LINES[${#WRAP_LINES[@]}]="$REPLY"
      return
    fi
    local chunk="${text:0:$width}"
    if [[ "${text:$width:1}" != " " && "$chunk" == *" "* ]]; then
      chunk="${chunk% *}"
    fi
    [[ -n "$chunk" ]] || chunk="${text:0:$width}"
    WRAP_LINES[${#WRAP_LINES[@]}]="$chunk"
    text="${text:${#chunk}}"
    while [[ "$text" == " "* ]]; do text="${text# }"; done
  done
  [[ -z "$text" ]] || WRAP_LINES[${#WRAP_LINES[@]}]="$text"
}

# Shared worker state-to-glyph/text/colour resolver for graph, tree, and pipeline views.
# Sets ST_PLAIN, ST_DISP, ST_COLOR, ST_IS_SPIN.
resolve_worker_state() {
  local w="$1"
  local eff_state="${2:-}"
  if [[ -z "$eff_state" ]] && (( w >= 0 )); then
    eff_state="${W_STATE[$w]}"
  fi
  local max_w="${3:-999}"
  local glyph="" label="" keep_glyph=0
  ST_COLOR=""
  ST_IS_SPIN=0

  if [[ "$eff_state" == "pending" ]]; then
    glyph="○"
    label="pending"
    ST_COLOR="$dim"
  elif [[ "$eff_state" == "running" ]]; then
    if (( W_ASKING[w] == 1 )); then
      glyph="?"
      keep_glyph=1
      if [[ -n "${W_ASK_AGE[$w]}" ]]; then
        fmt_elapsed "${W_ASK_AGE[$w]}"
        label="waiting ${REPLY}"
      else
        label="waiting"
      fi
      [[ -n "$c_asking" ]] && ST_COLOR="@@ASK_CLR@@"
    elif (( W_IS_STALE[w] == 1 )); then
      glyph="⚠"
      fmt_elapsed "${W_OUT_AGE[$w]}"
      label="stale ${REPLY}"
      ST_COLOR="$c_stale"
    else
      glyph="⠋"
      label="running"
      ST_COLOR="$c_running"
      ST_IS_SPIN=1
    fi
  else
    case "$eff_state" in
      completed)
        if [[ "${W_VERIFY[$w]}" == "fail" || "${W_VERIFY[$w]}" == "timeout" ]]; then
          glyph="✗"
          label="verify FAIL"
          ST_COLOR="$c_failed"
        else
          glyph="✓"
          label="completed"
          ST_COLOR="$c_completed"
        fi
        ;;
      failed)
        glyph="✗"
        label="failed"
        ST_COLOR="$c_failed"
        ;;
      stopped)
        glyph="⏸"
        label="stopped"
        ST_COLOR="$c_stopped"
        ;;
      lost)
        glyph="?"
        label="lost"
        ST_COLOR="$c_failed"
        ;;
      *)
        label="$eff_state"
        ;;
    esac
  fi

  if [[ -n "$glyph" ]]; then
    if (( keep_glyph == 0 && ${#glyph} + 1 + ${#label} > max_w && ${#label} <= max_w )); then
      ST_PLAIN="$label"
    else
      ST_PLAIN="${glyph} ${label}"
    fi
  else
    ST_PLAIN="$label"
  fi
  if (( ST_IS_SPIN == 1 )); then
    ST_DISP="${ST_PLAIN/⠋/@@SPIN@@}"
  else
    ST_DISP="$ST_PLAIN"
  fi
}

resolve_workspace_root() {
  local dir="${1%/}"
  if [[ "$dir" == /* ]]; then
    if [[ "$dir" == *"/.squad/workers" ]]; then
      printf '%s' "${dir%/.squad/workers}"
      return
    elif [[ "$dir" == *"/.squad" ]]; then
      printf '%s' "${dir%/.squad}"
      return
    elif [[ "$dir" == *"/.squad/"* ]]; then
      printf '%s' "${dir%/.squad/*}"
      return
    else
      printf '%s' "${dir%/*}"
      return
    fi
  fi
  local abs_dir
  if abs_dir="$(cd "$dir" 2>/dev/null && pwd)"; then
    if [[ "$abs_dir" == *"/.squad/workers" ]]; then
      printf '%s' "${abs_dir%/.squad/workers}"
      return
    elif [[ "$abs_dir" == *"/.squad" ]]; then
      printf '%s' "${abs_dir%/.squad}"
      return
    elif [[ "$abs_dir" == *"/.squad/"* ]]; then
      printf '%s' "${abs_dir%/.squad/*}"
      return
    fi
  fi
  if [[ "$dir" == *"/.squad/workers" ]]; then
    printf '%s' "${dir%/.squad/workers}"
  elif [[ "$dir" == *"/.squad" ]]; then
    printf '%s' "${dir%/.squad}"
  elif [[ "$dir" == *"/.squad/"* ]]; then
    printf '%s' "${dir%/.squad/*}"
  elif [[ "$dir" == ".squad"* ]]; then
    pwd
  else
    dirname "$dir"
  fi
}

read_history() {
  local ws_root="$1" since_epoch="$2"
  if [[ -n "${SQUAD_ORCHESTRATION_HISTORY_CMD:-}" ]]; then
    (cd "$ws_root" && eval "$SQUAD_ORCHESTRATION_HISTORY_CMD") 2>/dev/null || true
  elif command -v squad >/dev/null 2>&1; then
    (cd "$ws_root" && squad history --since "$since_epoch") 2>/dev/null || true
  fi
}

classify_msg() {
  local content="$1"
  if [[ "$content" == QUESTION* ]]; then
    REPLY="QUESTION"
  elif [[ "$content" == ANSWER* ]]; then
    REPLY="ANSWER"
  elif [[ "$content" == *" completed task "* ]]; then
    REPLY="done"
  elif [[ "$content" == *" failed"* ]]; then
    REPLY="failed"
  else
    REPLY="brief"
  fi
}

clean_msg_preview() {
  local type="$1" content="$2"
  case "$type" in
    QUESTION)
      if [[ "$content" =~ ^QUESTION([[:space:]]+from[^:]*:)?[[:space:]]*:?[[:space:]]*(.*)$ ]]; then
        REPLY="${BASH_REMATCH[2]}"
      else
        REPLY="$content"
      fi
      ;;
    ANSWER)
      if [[ "$content" =~ ^ANSWER([[:space:]]+from[^:]*:)?[[:space:]]*:?[[:space:]]*(.*)$ ]]; then
        REPLY="${BASH_REMATCH[2]}"
      else
        REPLY="$content"
      fi
      ;;
    done)
      if [[ "$content" =~ (completed task .*) ]]; then
        REPLY="${BASH_REMATCH[1]}"
      else
        REPLY="$content"
      fi
      ;;
    *)
      REPLY="$content"
      ;;
  esac
}

resolve_plan_file() {
  local raw_p="${1:-}"
  REPLY=""
  [[ -n "$raw_p" && "$raw_p" != "(no plan)" && "$raw_p" != "none" ]] || return 0
  case "$raw_p" in
    *$'\n'*|*$'\r'*) return 0 ;;
  esac
  local cand="$raw_p"
  if [[ "$cand" != /* ]]; then
    cand="${WS_ROOT}/${cand}"
  fi
  if [[ -f "$cand" && -r "$cand" ]]; then
    local p_dir
    if p_dir="$(cd "${cand%/*}" 2>/dev/null && pwd -P)"; then
      REPLY="${p_dir}/${cand##*/}"
    else
      REPLY="$cand"
    fi
  fi
  return 0
}

# Prints tab-separated lines: id<TAB>engine<TAB>deps from ## Tasks of a plan file.
# Only matches '- <id> (<meta>): ...' lines; ignores wave headings and prose.
parse_plan_tasks() {
  local plan_file="$1" line heading in_tasks=0 tid rest meta eng after deps dep
  local task_re='^[[:space:]]*[-*][[:space:]]+([A-Za-z0-9._-]+)[[:space:]]*\(([^)]*)\)([[:space:]]*:.*)$'
  local deps_re='[Dd][Ee][Pp][Ee][Nn][Dd][Ss] [Oo][Nn]:(.*)'
  local paren_re='\([^)]*\)' sentence_re='\.[[:space:]]+.*$'
  REPLY=""
  T_ID=() T_DEPS=() T_ENGINE=() T_TIER=() T_ROLE=() T_DEPTH=()
  [[ -f "$plan_file" && -r "$plan_file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line//$'\r'/}"
    if [[ "$line" =~ ^##[[:space:]]+ ]]; then
      heading="${line#\#\#}"
      heading="${heading#"${heading%%[![:space:]]*}"}"
      heading="${heading%"${heading##*[![:space:]:]}"}"
      in_tasks=0
      [[ "$heading" != [Tt][Aa][Ss][Kk][Ss] ]] || in_tasks=1
      continue
    fi
    (( in_tasks == 1 )) || continue
    [[ "$line" =~ $task_re ]] || continue
    tid="${BASH_REMATCH[1]}" meta="${BASH_REMATCH[2]}" after="${BASH_REMATCH[3]}"
    local task_meta="${meta%%[,;]*}" tier="" role=""
    eng="${task_meta%%[[:space:]]*}"
    if [[ "$task_meta" == *[[:space:]]* ]]; then
      tier="${task_meta#*${eng}}"; tier="${tier#"${tier%%[![:space:]]*}"}"
    fi
    if [[ "$meta" == *,* ]]; then
      role="${meta#*,}"; role="${role#"${role%%[![:space:]]*}"}"; role="${role%"${role##*[![:space:]]}"}"
    fi
    eng="${eng#"${eng%%[![:space:]]*}"}"
    eng="${eng%"${eng##*[![:space:]]}"}"
    [[ "$eng" =~ ^[A-Za-z0-9_-]+$ ]] || eng=""
    deps=""
    if [[ "$after" =~ $deps_re ]]; then
      rest="${BASH_REMATCH[1]}"
      while [[ "$rest" =~ $paren_re ]]; do rest="${rest/"${BASH_REMATCH[0]}"/}"; done
      if [[ "$rest" =~ $sentence_re ]]; then rest="${rest%"${BASH_REMATCH[0]}"}"; fi
      rest="${rest%%;*}"
      rest="${rest%"${rest##*[![:space:]]}"}"; rest="${rest%.}"
      while [[ -n "$rest" ]]; do
        dep="${rest%%,*}"
        if [[ "$rest" == *,* ]]; then rest="${rest#*,}"; else rest=""; fi
        dep="${dep#"${dep%%[![:space:]]*}"}"
        dep="${dep%"${dep##*[![:space:]]}"}"; dep="${dep%.}"
        case "$dep" in ''|[Nn][Oo][Nn][Ee]|[Nn]/[Aa]|-) continue ;; esac
        [[ "$dep" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        deps+="${deps:+, }$dep"
      done
    fi
    T_ID+=("$tid"); T_DEPS+=("${deps//,/}"); T_ENGINE+=("$eng"); T_TIER+=("$tier"); T_ROLE+=("$role")
    REPLY+="$tid"$'\t'"$eng"$'\t'"$deps"$'\n'
  done < "$plan_file"
}

plan_task_depth() {
  local n=${#T_ID[@]} i j dep pass depth
  T_DEPTH=()
  for (( i=0; i<n; i++ )); do T_DEPTH[$i]=0; done
  for (( pass=0; pass<n; pass++ )); do
    for (( i=0; i<n; i++ )); do
      for dep in ${T_DEPS[$i]}; do
        for (( j=0; j<n; j++ )); do
          if [[ "$dep" == "${T_ID[$j]}" ]]; then
            depth=$(( T_DEPTH[j] + 1 ))
            (( depth < n )) || depth=$(( n - 1 ))
            (( depth <= T_DEPTH[i] )) || T_DEPTH[$i]=$depth
          fi
        done
      done
    done
  done
}

load_report_facts() {
  local path="${W_REPORT[$1]:-}" line
  REPLY_CHANGED="" REPLY_NOTES=""
  [[ -f "$path" && -r "$path" ]] || return 0
  line="$(grep -m 1 '^Changed: ' "$path" 2>/dev/null || true)"
  REPLY_CHANGED="${line#Changed: }"
  line="$(grep -m 1 '^Knowledge: injected ' "$path" 2>/dev/null || true)"
  REPLY_NOTES="${line#Knowledge: injected }"
}

worker_next_action() {
  local i="$1"
  REPLY=""
  if [[ "${W_ASKING[$i]:-0}" == 1 ]]; then REPLY=answer
  elif [[ "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout || "${W_STATE[$i]:-}" == failed ]]; then REPLY=fix
  elif [[ "${W_STATE[$i]:-}" == lost ]]; then REPLY=resume
  elif [[ "${W_MERGE_STATE[$i]:-}" == merged || -n "${W_MERGED[$i]:-}" ]]; then REPLY="done"
  elif [[ "${W_STATE[$i]:-}" == completed && -n "${W_WORKTREE[$i]:-}" && "${W_MERGE_STATE[$i]:-}" != discarded && -z "${W_DISCARDED[$i]:-}" ]]; then REPLY=merge
  elif [[ "${W_STATE[$i]:-}" == running ]]; then REPLY="wait"
  elif [[ "${W_STATE[$i]:-}" == completed ]]; then REPLY="done"
  fi
}

WS_ROOT="$(resolve_workspace_root "$workers_dir")"
WS_NAME="${WS_ROOT##*/}"
[[ -n "$WS_NAME" ]] || WS_NAME="$(basename "$WS_ROOT")"
SINCE_HHMM="$(format_time "$since")"

# Cached data arrays populated by load_data
W_NAME=()
W_OWNED=()
W_VERDICT=()
W_REPORT=()
W_SANDBOX=()
W_PLAN_TASK=()
W_COST_STATUS=()
W_COST=()
W_ATTEMPT=()
W_LOOP_MAX=()
W_LOOP_ITER=()
W_GATES=()
W_STARTED=()
W_FINISHED=()
W_PLAN_NAME=()
W_PLAN_PATH=()
W_STATE=()
W_ENGINE=()
W_MODEL=()
W_TOK=()
W_ELAPSED=()
W_WORKTREE=()
W_ROUND=()
W_ROLE=()
W_PARENT=()
W_DEPTH=()
W_BRANCH_TOK=()
W_KIDS_TOTAL=()
W_KIDS_DONE=()
W_KIDS_RUNNING=()
W_SM_INDEX=()
W_LAST_TYPE=()
W_LAST_TS=()
W_ASKING=()
W_ASK_H_IDX=()
W_EDGE_ARROW=()
W_EDGE_TEXT=()
W_EDGE_TYPE=()
W_MSG_RECENT=()
W_STATUS_FILE=()
W_LOG=()
W_MODEL_TIER=()
W_VERIFY=()
W_SCOPE_VIOLATION=()
W_MERGED=()
W_DISCARDED=()
W_MERGE_STATE=()
W_ACTIVITY=()
W_OUT_AGE=()
W_IS_STALE=()
W_ASK_TS=()
W_ASK_AGE=()
W_ROUND_REASON=()
W_DEPS=()
W_MGR=()
W_REASON=()
W_EXIT=()
W_PATCH=()
W_TOK_IN=()
W_TOK_CACHED=()
W_TOK_OUT=()
W_ACTUAL_MODEL=()
SM_LIST=()

P_NAME=()
P_FILE=()
P_ACTIVE=()
P_LAST_TS=()
P_DONE_CNT=()
P_FAIL_CNT=()
P_TOK=()
P_TASK_TOTAL=()
P_TASK_DONE=()
P_TOT_CNT=()
P_ORDER=()

PT_PLAN=()
PT_ID=()
PT_ENGINE=()
PT_DEPS=()

H_TS=()
H_FROM=()
H_TO=()
H_TYPE=()
H_BODY=()
H_TAIL=()

DATA_NOW=0
MANAGER_ID="manager"
INFERRED_MANAGER_ID="manager"
MANAGERS_LIST=()
TOTAL_WORKERS=0
RUNNING_COUNT=0
COMPLETED_COUNT=0
FAILED_COUNT=0
STOPPED_COUNT=0
LOST_COUNT=0
VERIFY_FAIL_COUNT=0
TOTAL_TOKENS=0

AUTO_CLOSE_PINNED=0
AUTO_CLOSE_COUNTING=0
AUTO_CLOSE_REMAINING=0

FRAME_TPL=("" "" "" "")
BASE_FRAME_TPL=()
BASE_FRAME_ROWS=()
LIST_NORMAL_ROW=() LIST_SELECTED_ROW=()
base_frame_valid=0
history_source_stamp=""
history_read_at=-10
history_snapshot=""
inference_key=""
matching_key=""
C_LAST_TYPE=() C_LAST_TS=() C_ASKING=() C_ASK_TS=() C_ASK_H_IDX=()

load_data() {
  base_frame_valid=0
  W_NAME=()
  W_OWNED=()
  W_VERDICT=()
  W_REPORT=()
  W_SANDBOX=()
  W_PLAN_TASK=()
  W_COST_STATUS=()
  W_COST=()
  W_ATTEMPT=()
  W_LOOP_MAX=()
  W_LOOP_ITER=()
  W_GATES=()
W_STARTED=()
  W_FINISHED=()
  W_PLAN_NAME=()
  W_PLAN_PATH=()
  W_STATE=()
  W_ENGINE=()
  W_MODEL=()
  W_TOK=()
  W_ELAPSED=()
  W_WORKTREE=()
  W_ROUND=()
  W_ROLE=()
  W_PARENT=()
  W_DEPTH=()
  W_BRANCH_TOK=()
  W_KIDS_TOTAL=()
  W_KIDS_DONE=()
  W_KIDS_RUNNING=()
  W_SM_INDEX=()
  W_LAST_TYPE=()
  W_LAST_TS=()
  W_ASKING=()
  W_ASK_H_IDX=()
  W_EDGE_ARROW=()
  W_EDGE_TEXT=()
  W_EDGE_TYPE=()
  W_MSG_RECENT=()
  W_STATUS_FILE=()
  W_LOG=()
  W_MODEL_TIER=()
  W_VERIFY=()
  W_SCOPE_VIOLATION=()
  W_MERGED=()
  W_DISCARDED=()
  W_MERGE_STATE=()
  W_ACTIVITY=()
  W_OUT_AGE=()
  W_IS_STALE=()
  W_ASK_TS=()
  W_ASK_AGE=()
  W_ROUND_REASON=()
  W_DEPS=()
  W_MGR=()
  W_TITLE=()
  W_PREV_STATE=()
  W_REASON=()
  W_EXIT=()
  W_PATCH=()
  W_TOK_IN=()
  W_TOK_CACHED=()
  W_TOK_OUT=()
  W_ACTUAL_MODEL=()
  SM_LIST=()

  P_NAME=()
  P_FILE=()
  P_ACTIVE=()
  P_LAST_TS=()
  P_DONE_CNT=()
  P_FAIL_CNT=()
  P_TOK=()
  P_TASK_TOTAL=()
  P_TASK_DONE=()
  P_TOT_CNT=()
  P_ORDER=()

  PT_PLAN=()
  PT_ID=()
  PT_ENGINE=()
  PT_DEPS=()

  MANAGERS_LIST=()

  DATA_NOW="${SQUAD_ORCHESTRATION_NOW:-$(date +%s)}"
  TOTAL_WORKERS=0
  RUNNING_COUNT=0
  COMPLETED_COUNT=0
  FAILED_COUNT=0
  STOPPED_COUNT=0
  LOST_COUNT=0
  VERIFY_FAIL_COUNT=0
  TOTAL_TOKENS=0

  local stale_secs="${SQUAD_ORCHESTRATION_STALE_SECS:-120}"
  [[ "$stale_secs" =~ ^[0-9]+$ ]] || stale_secs=120

  local prev_started=() prev_state=() prev_verify=() prev_scope=()
  local status_file line k v
  local raw_worker=() raw_started=() raw_finished=() raw_plan=() raw_state=()
  local raw_pids=() raw_engine=() raw_model=() raw_tok=() raw_worktree=()
  local raw_status=() raw_log=() raw_tier=() raw_verify=() raw_scope=() raw_merged=() raw_discarded=()
  local raw_gates=()
  local raw_loop_iter=()
  local raw_loop_max=()
  local raw_attempt=()
  local raw_cost=()
  local raw_cost_status=()
  local raw_plan_task=()
  local raw_sandbox=()
  local raw_report=()
  local raw_verdict=()
  local raw_role=() raw_parent=() raw_depth=() raw_mgr=() raw_round=() raw_title=() raw_act=() raw_owned=()
  local raw_reason=() raw_exit=() raw_patch=() raw_tok_in=() raw_tok_cached=() raw_tok_out=() raw_actual_model=()

  local status_file line k v
  if [[ -d "$workers_dir" ]]; then
    for status_file in "$workers_dir"/*.status; do
      [[ -e "$status_file" ]] || continue
      local f_worker="" f_started="" f_finished="" f_plan="" f_state="" f_pid=""
      local f_engine="" f_model="" f_tok_in="" f_tok_cached="" f_tok_out="" f_tokens="" f_worktree=""
      local f_role="" f_parent="" f_depth="" f_manager="" f_title="" f_act="" f_owned=""
      local f_reason="" f_exit="" f_patch="" f_actual_model=""
      local f_gates=""
      local f_loop_iter=""
      local f_loop_max=""
      local f_attempt=""
      local f_cost=""
      local f_cost_status=""
      local f_plan_task=""
      local f_sandbox=""
      local f_report=""
      local f_verdict=""
      local f_tier="" f_verify="" f_scope="" f_merged="" f_discarded="" f_log=""
      while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* ]] || continue
        k="${line%%=*}"
        case "$k" in
          worker|started|finished|plan|state|pid|engine|model|model_tier|gates|loop_iter|loop_max|attempt|cost_usd|cost_status|plan_task|sandbox|report|verdict|verify|scope_violation|merged|discarded|log|tokens_in|tokens_cached|tokens_out|tokens|worktree|role|parent|depth|manager|title|activity|owned|reason|exit|patch|actual_model) ;;
          *) continue ;;
        esac
        sanitize_text "${line#*=}"
        v="$REPLY"
        case "$k" in
          worker)          f_worker="$v" ;;
          started)         f_started="$v" ;;
          finished)        f_finished="$v" ;;
          plan)            f_plan="$v" ;;
          state)           f_state="$v" ;;
          pid)             f_pid="$v" ;;
          engine)          f_engine="$v" ;;
          model)           f_model="$v" ;;
          model_tier)      f_tier="$v" ;;
          verify)          f_verify="$v" ;;
          scope_violation) f_scope="$v" ;;
          merged)          f_merged="$v" ;;
          discarded)       f_discarded="$v" ;;
          log)             f_log="$v" ;;
          tokens_in)       f_tok_in="$v" ;;
          tokens_cached)   f_tok_cached="$v" ;;
          tokens_out)      f_tok_out="$v" ;;
          tokens)          f_tokens="$v" ;;
          actual_model)    f_actual_model="$v" ;;
          reason)          f_reason="$v" ;;
          exit)            f_exit="$v" ;;
          patch)           f_patch="$v" ;;
          worktree)        f_worktree="$v" ;;
          role)            f_role="$v" ;;
          parent)          f_parent="$v" ;;
          depth)           f_depth="$v" ;;
          manager) f_manager="$v" ;;
          title)   f_title="$v" ;;
          activity) f_act="$v" ;;
          gates) f_gates="$v" ;;
          loop_iter) f_loop_iter="$v" ;;
          loop_max) f_loop_max="$v" ;;
          attempt) f_attempt="$v" ;;
          cost_usd) f_cost="$v" ;;
          cost_status) f_cost_status="$v" ;;
          plan_task) f_plan_task="$v" ;;
          sandbox) f_sandbox="$v" ;;
          report) f_report="$v" ;;
          verdict) f_verdict="$v" ;;
          owned) f_owned="$v" ;;
        esac
      done < "$status_file"

      [[ -n "$f_started" && "$f_started" =~ ^[0-9]+$ ]] || continue
      (( f_started >= since )) || continue
      [[ -n "$f_worker" ]] || continue

      local found_idx=-1
      local idx=0 w_cnt="${#raw_worker[@]}"
      while (( idx < w_cnt )); do
        if [[ "${raw_worker[$idx]}" == "$f_worker" ]]; then
          found_idx="$idx"
          break
        fi
        idx=$(( idx + 1 ))
      done

      local clean_in="${f_tok_in//[^0-9]/}"
      local clean_out="${f_tok_out//[^0-9]/}"
      local clean_tok="${f_tokens//[^0-9]/}"
      local f_tok=0
      if [[ -n "$clean_in" || -n "$clean_out" ]]; then
        f_tok=$(( ${clean_in:-0} + ${clean_out:-0} ))
      elif [[ -n "$clean_tok" ]]; then
        f_tok=$(( clean_tok ))
      fi

      if (( found_idx < 0 )); then
        found_idx="$w_cnt"
        raw_worker[$found_idx]="$f_worker"
        raw_round[$found_idx]=1
        raw_started[$found_idx]="$f_started"
        raw_finished[$found_idx]="$f_finished"
        raw_plan[$found_idx]="$f_plan"
        raw_state[$found_idx]="$f_state"
        raw_pids[$found_idx]="$f_pid"
        raw_engine[$found_idx]="$f_engine"
        raw_model[$found_idx]="$f_model"
        raw_tok[$found_idx]="$f_tok"
        raw_worktree[$found_idx]="$f_worktree"
        raw_role[$found_idx]="${f_role:-dev}"
        raw_parent[$found_idx]="$f_parent"
        raw_depth[$found_idx]="$f_depth"
        raw_mgr[$found_idx]="$f_manager"
        raw_status[$found_idx]="$status_file"
        raw_log[$found_idx]="$f_log"
        raw_tier[$found_idx]="$f_tier"
        raw_verify[$found_idx]="$f_verify"
        raw_scope[$found_idx]="$f_scope"
        raw_merged[$found_idx]="$f_merged"
        raw_discarded[$found_idx]="$f_discarded"
        raw_title[$found_idx]="$f_title"
        raw_act[$found_idx]="$f_act"
        raw_owned[$found_idx]="$f_owned"
        raw_verdict[$found_idx]="$f_verdict"
        raw_report[$found_idx]="$f_report"
        raw_sandbox[$found_idx]="$f_sandbox"
        raw_plan_task[$found_idx]="$f_plan_task"
        raw_cost_status[$found_idx]="$f_cost_status"
        raw_cost[$found_idx]="$f_cost"
        raw_attempt[$found_idx]="$f_attempt"
        raw_loop_max[$found_idx]="$f_loop_max"
        raw_loop_iter[$found_idx]="$f_loop_iter"
        raw_gates[$found_idx]="$f_gates"
        raw_reason[$found_idx]="$f_reason"
        raw_exit[$found_idx]="$f_exit"
        raw_patch[$found_idx]="$f_patch"
        raw_tok_in[$found_idx]="${clean_in:-0}"
        raw_tok_cached[$found_idx]="${f_tok_cached//[^0-9]/}"
        raw_tok_out[$found_idx]="${clean_out:-0}"
        raw_actual_model[$found_idx]="$f_actual_model"
        prev_started[$found_idx]=-1
        prev_state[$found_idx]=""
        prev_verify[$found_idx]=""
        prev_scope[$found_idx]=""
      else
        raw_round[$found_idx]=$(( raw_round[$found_idx] + 1 ))
        if [[ -n "$f_parent" && -z "${raw_parent[$found_idx]}" ]]; then
          raw_parent[$found_idx]="$f_parent"
        fi
        if [[ -n "$f_manager" && -z "${raw_mgr[$found_idx]}" ]]; then
          raw_mgr[$found_idx]="$f_manager"
        fi
        if (( f_started >= raw_started[$found_idx] )); then
          [[ -z "$f_manager" ]] || raw_mgr[$found_idx]="$f_manager"
          prev_started[$found_idx]="${raw_started[$found_idx]}"
          prev_state[$found_idx]="${raw_state[$found_idx]}"
          prev_verify[$found_idx]="${raw_verify[$found_idx]}"
          prev_scope[$found_idx]="${raw_scope[$found_idx]}"
          raw_started[$found_idx]="$f_started"
          raw_title[$found_idx]="$f_title"
          raw_act[$found_idx]="$f_act"
          raw_owned[$found_idx]="$f_owned"
        raw_verdict[$found_idx]="$f_verdict"
        raw_report[$found_idx]="$f_report"
        raw_sandbox[$found_idx]="$f_sandbox"
        raw_plan_task[$found_idx]="$f_plan_task"
        raw_cost_status[$found_idx]="$f_cost_status"
        raw_cost[$found_idx]="$f_cost"
        raw_attempt[$found_idx]="$f_attempt"
        raw_loop_max[$found_idx]="$f_loop_max"
        raw_loop_iter[$found_idx]="$f_loop_iter"
        raw_gates[$found_idx]="$f_gates"
          raw_reason[$found_idx]="$f_reason"
          raw_exit[$found_idx]="$f_exit"
          raw_patch[$found_idx]="$f_patch"
          raw_tok_in[$found_idx]="${clean_in:-0}"
          raw_tok_cached[$found_idx]="${f_tok_cached//[^0-9]/}"
          raw_tok_out[$found_idx]="${clean_out:-0}"
          raw_actual_model[$found_idx]="$f_actual_model"
          raw_finished[$found_idx]="$f_finished"
          raw_plan[$found_idx]="$f_plan"
          raw_state[$found_idx]="$f_state"
          raw_pids[$found_idx]="$f_pid"
          raw_engine[$found_idx]="$f_engine"
          raw_model[$found_idx]="$f_model"
          raw_tok[$found_idx]="$f_tok"
          raw_worktree[$found_idx]="$f_worktree"
          raw_status[$found_idx]="$status_file"
          raw_log[$found_idx]="$f_log"
          raw_tier[$found_idx]="$f_tier"
          raw_verify[$found_idx]="$f_verify"
          raw_scope[$found_idx]="$f_scope"
          raw_merged[$found_idx]="$f_merged"
          raw_discarded[$found_idx]="$f_discarded"
          [[ -z "$f_role" ]] || raw_role[$found_idx]="$f_role"
          [[ -z "$f_parent" ]] || raw_parent[$found_idx]="$f_parent"
          [[ -z "$f_depth" ]] || raw_depth[$found_idx]="$f_depth"
        elif (( prev_started[found_idx] < 0 || f_started >= prev_started[found_idx] )); then
          prev_started[$found_idx]="$f_started"
          prev_state[$found_idx]="$f_state"
          prev_verify[$found_idx]="$f_verify"
          prev_scope[$found_idx]="$f_scope"
        fi
      fi
    done
  fi

  # Read raw history to infer MANAGER_ID from sender frequency
  local history_raw
  local source_stamp="override"
  if [[ -z "${SQUAD_ORCHESTRATION_HISTORY_CMD:-}" ]]; then
    if [[ "$OSTYPE" == darwin* ]]; then
      source_stamp="$(stat -f '%m:%z' "$WS_ROOT/.squad/messages.db" "$WS_ROOT/.squad/messages.db-wal" 2>/dev/null || true)"
    else
      source_stamp="$(stat -c '%Y:%s' "$WS_ROOT/.squad/messages.db" "$WS_ROOT/.squad/messages.db-wal" 2>/dev/null || true)"
    fi
  fi
  if [[ "$source_stamp" == override || "$source_stamp" != "$history_source_stamp" ]] || (( SECONDS - history_read_at >= 10 )); then
    history_snapshot="$(read_history "$WS_ROOT" "$since")"
    history_source_stamp="$source_stamp"
    history_read_at=$SECONDS
  fi
  history_raw="$history_snapshot"
  local regex="^[[:space:]*]*\\[([^]]+)\\][[:space:]]+([^[:space:]]+)[[:space:]]*->[[:space:]]*([^:]+):[[:space:]]*(.*)$"
  local raw_names="|" raw_name
  for raw_name in ${raw_worker[@]+"${raw_worker[@]}"}; do raw_names+="$raw_name|"; done
  local next_inference_key="$raw_names"$'\n'"$history_raw"
  if [[ "$next_inference_key" != "$inference_key" ]]; then
    local sender_names=()
    local sender_counts=()
    local raw_line
    while IFS= read -r raw_line; do
      [[ -n "$raw_line" ]] || continue
      if [[ "$raw_line" =~ $regex ]]; then
        local h_from="${BASH_REMATCH[2]}"
        if [[ "$raw_names" != *"|$h_from|"* ]]; then
          local s_i=0 s_cnt="${#sender_names[@]}" s_found=-1
          while (( s_i < s_cnt )); do
            if [[ "${sender_names[$s_i]}" == "$h_from" ]]; then
              s_found="$s_i"
              break
            fi
            s_i=$(( s_i + 1 ))
          done
          if (( s_found < 0 )); then
            sender_names[$s_cnt]="$h_from"
            sender_counts[$s_cnt]=1
          else
            sender_counts[$s_found]=$(( sender_counts[$s_found] + 1 ))
          fi
        fi
      fi
    done <<< "$history_raw"

    local best_sender="" best_cnt=0 s_i=0 s_cnt="${#sender_names[@]}"
    while (( s_i < s_cnt )); do
      if (( sender_counts[$s_i] > best_cnt )); then
        best_cnt="${sender_counts[$s_i]}"
        best_sender="${sender_names[$s_i]}"
      fi
      s_i=$(( s_i + 1 ))
    done
    INFERRED_MANAGER_ID="${best_sender:-manager}"

    inference_key="$next_inference_key"
  fi

  local VIEW_MANAGER_ID="${SQUAD_MANAGER_ID:-}"
  if [[ -z "$VIEW_MANAGER_ID" ]]; then
    VIEW_MANAGER_ID="$INFERRED_MANAGER_ID"
  fi
  MANAGER_ID="$VIEW_MANAGER_ID"

  # Resolve manager and visibility for each raw worker
  local raw_cnt="${#raw_worker[@]}"
  local raw_eff_mgr=()
  local raw_shown=()
  local ri=0
  while (( ri < raw_cnt )); do
    local cur_idx="$ri"
    local visited=0
    while [[ -n "${raw_parent[$cur_idx]:-}" ]] && (( visited < raw_cnt )); do
      local p_name="${raw_parent[$cur_idx]}"
      local p_found=-1
      local pj=0
      while (( pj < raw_cnt )); do
        if [[ "${raw_worker[$pj]}" == "$p_name" ]]; then
          p_found="$pj"
          break
        fi
        pj=$(( pj + 1 ))
      done
      if (( p_found < 0 )); then
        break
      fi
      cur_idx="$p_found"
      visited=$(( visited + 1 ))
    done

    local eff_m=""
    if [[ -n "${raw_mgr[$cur_idx]:-}" ]]; then
      eff_m="${raw_mgr[$cur_idx]}"
    elif [[ -n "${raw_mgr[$ri]:-}" ]]; then
      eff_m="${raw_mgr[$ri]}"
    fi
    raw_eff_mgr[$ri]="$eff_m"

    local is_shown=0
    if (( all_managers == 1 )); then
      is_shown=1
    else
      if [[ "$eff_m" == "$VIEW_MANAGER_ID" ]]; then
        is_shown=1
      elif [[ -z "$eff_m" && -z "${SQUAD_MANAGER_ID:-}" ]]; then
        # Legacy status files (no manager=) are hidden once the manager id is known.
        is_shown=1
      fi
    fi
    raw_shown[$ri]="$is_shown"
    ri=$(( ri + 1 ))
  done

  # Populate W_* with shown workers
  local final_pids=()
  ri=0
  while (( ri < raw_cnt )); do
    if (( raw_shown[ri] == 1 )); then
      local w_idx="${#W_NAME[@]}"
      W_NAME[$w_idx]="${raw_worker[$ri]}"
      W_STARTED[$w_idx]="${raw_started[$ri]}"
      W_FINISHED[$w_idx]="${raw_finished[$ri]}"
      W_PLAN_NAME[$w_idx]="${raw_plan[$ri]}"
      W_STATE[$w_idx]="${raw_state[$ri]}"
      final_pids[$w_idx]="${raw_pids[$ri]}"
      W_ENGINE[$w_idx]="${raw_engine[$ri]}"
      W_MODEL[$w_idx]="${raw_model[$ri]}"
      W_TOK[$w_idx]="${raw_tok[$ri]}"
      W_WORKTREE[$w_idx]="${raw_worktree[$ri]}"
      W_ROLE[$w_idx]="${raw_role[$ri]}"
      W_PARENT[$w_idx]="${raw_parent[$ri]}"
      W_DEPTH[$w_idx]="${raw_depth[$ri]}"
      W_ROUND[$w_idx]="${raw_round[$ri]}"
      W_PLAN_PATH[$w_idx]="${raw_plan[$ri]}"
      W_STATUS_FILE[$w_idx]="${raw_status[$ri]}"
      W_LOG[$w_idx]="${raw_log[$ri]}"
      W_MODEL_TIER[$w_idx]="${raw_tier[$ri]}"
      W_VERIFY[$w_idx]="${raw_verify[$ri]}"
      W_SCOPE_VIOLATION[$w_idx]="${raw_scope[$ri]}"
      W_MERGED[$w_idx]="${raw_merged[$ri]}"
      W_DISCARDED[$w_idx]="${raw_discarded[$ri]}"
      W_TITLE[$w_idx]="${raw_title[$ri]:-}"
      W_GATES[$w_idx]="${raw_gates[$ri]:-}"
      W_LOOP_ITER[$w_idx]="${raw_loop_iter[$ri]:-}"
      W_LOOP_MAX[$w_idx]="${raw_loop_max[$ri]:-}"
      W_ATTEMPT[$w_idx]="${raw_attempt[$ri]:-}"
      W_COST[$w_idx]="${raw_cost[$ri]:-}"
      W_COST_STATUS[$w_idx]="${raw_cost_status[$ri]:-}"
      W_PLAN_TASK[$w_idx]="${raw_plan_task[$ri]:-}"
      W_SANDBOX[$w_idx]="${raw_sandbox[$ri]:-}"
      W_REPORT[$w_idx]="${raw_report[$ri]:-}"
      W_VERDICT[$w_idx]="${raw_verdict[$ri]:-}"
      W_OWNED[$w_idx]="${raw_owned[$ri]:-}"
      W_REASON[$w_idx]="${raw_reason[$ri]:-}"
      W_EXIT[$w_idx]="${raw_exit[$ri]:-}"
      W_PATCH[$w_idx]="${raw_patch[$ri]:-}"
      W_TOK_IN[$w_idx]="${raw_tok_in[$ri]:-0}"
      W_TOK_CACHED[$w_idx]="${raw_tok_cached[$ri]:-0}"
      W_TOK_OUT[$w_idx]="${raw_tok_out[$ri]:-0}"
      W_ACTUAL_MODEL[$w_idx]="${raw_actual_model[$ri]:-}"
      W_PREV_STATE[$w_idx]="${prev_state[$ri]:-}"
      prev_state[$w_idx]="${prev_state[$ri]}"
      prev_verify[$w_idx]="${prev_verify[$ri]}"
      prev_scope[$w_idx]="${prev_scope[$ri]}"
      local assigned_m="${raw_eff_mgr[$ri]}"
      if [[ -z "$assigned_m" ]]; then
        if (( all_managers == 1 )); then
          assigned_m="$INFERRED_MANAGER_ID"
        else
          assigned_m="$VIEW_MANAGER_ID"
        fi
      fi
      W_MGR[$w_idx]="$assigned_m"
    fi
    ri=$(( ri + 1 ))
  done
  TOTAL_WORKERS="${#W_NAME[@]}"

  # Finalize worker fields and aggregate counts
  local cost_batch_input=""
  local wi=0
  while (( wi < TOTAL_WORKERS )); do
    local st="${W_STATE[$wi]}"
    local pid="${final_pids[$wi]}"
    if [[ "$st" == "running" ]]; then
      if [[ -z "$pid" ]] || ! squad_pid_alive "$pid"; then
        st="lost"
      fi
    fi
    W_STATE[$wi]="$st"

    W_MERGE_STATE[$wi]=""
    W_ACTIVITY[$wi]=""
    W_OUT_AGE[$wi]=""
    W_IS_STALE[$wi]=0
    W_ASK_TS[$wi]=""
    W_ASK_AGE[$wi]=""
    W_ROUND_REASON[$wi]=""

    if [[ "$st" == "running" ]]; then
      local live_file="${W_STATUS_FILE[$wi]%.status}.live"
      if [[ -n "${W_STATUS_FILE[$wi]}" && -f "$live_file" ]]; then
        local l_line lk lv l_tok_in="" l_tok_out="" l_act=""
        while IFS= read -r l_line || [[ -n "$l_line" ]]; do
          [[ "$l_line" == *=* ]] || continue
          lk="${l_line%%=*}"
          lv="${l_line#*=}"
          case "$lk" in
            tokens_in)  l_tok_in="$lv" ;;
            tokens_out) l_tok_out="$lv" ;;
            activity)   l_act="$lv" ;;
          esac
        done < "$live_file"
        local clean_l_in="${l_tok_in//[^0-9]/}"
        local clean_l_out="${l_tok_out//[^0-9]/}"
        if [[ -n "$clean_l_in" || -n "$clean_l_out" ]]; then
          W_TOK[$wi]=$(( ${clean_l_in:-0} + ${clean_l_out:-0} ))
        fi
        if [[ -n "$l_act" ]]; then
          sanitize_text "$l_act"
          W_ACTIVITY[$wi]="$REPLY"
        fi
      fi
      [[ -n "${W_ACTIVITY[$wi]}" ]] || W_ACTIVITY[$wi]="${raw_act[$wi]:-}"
      local log_path="${W_LOG[$wi]}"
      if [[ -n "$log_path" && "$log_path" != /* && ! -e "$log_path" && -e "$WS_ROOT/$log_path" ]]; then
        log_path="$WS_ROOT/$log_path"
      fi
      if [[ -n "$log_path" && -e "$log_path" ]]; then
        local log_mtime=""
        log_mtime="$(squad_file_mtime "$log_path" || true)"
        if [[ "$log_mtime" =~ ^[0-9]+$ ]]; then
          local out_age=$(( DATA_NOW - log_mtime ))
          (( out_age >= 0 )) || out_age=0
          W_OUT_AGE[$wi]="$out_age"
          if (( out_age > stale_secs )); then
            W_IS_STALE[$wi]=1
          fi
        fi
      fi
    elif [[ "$st" == "completed" ]]; then
      if [[ "${W_VERIFY[$wi]}" == "fail" || "${W_VERIFY[$wi]}" == "timeout" ]]; then
        VERIFY_FAIL_COUNT=$(( VERIFY_FAIL_COUNT + 1 ))
      fi
      if [[ -n "${W_MERGED[$wi]}" ]]; then
        W_MERGE_STATE[$wi]="merged"
      elif [[ -n "${W_DISCARDED[$wi]}" ]]; then
        W_MERGE_STATE[$wi]="discarded"
      elif [[ -n "${W_WORKTREE[$wi]}" && -d "${W_WORKTREE[$wi]}" ]]; then
        W_MERGE_STATE[$wi]="unmerged"
      fi
    fi

    if (( W_ROUND[wi] >= 2 )); then
      if [[ "${prev_verify[$wi]}" == "fail" || "${prev_verify[$wi]}" == "timeout" ]]; then
        W_ROUND_REASON[$wi]="verify fail"
      elif [[ -n "${prev_scope[$wi]}" ]]; then
        W_ROUND_REASON[$wi]="scope"
      elif [[ "${prev_state[$wi]}" == "failed" ]]; then
        W_ROUND_REASON[$wi]="failed"
      elif [[ "${prev_state[$wi]}" == "stopped" ]]; then
        W_ROUND_REASON[$wi]="stopped"
      else
        W_ROUND_REASON[$wi]="fix"
      fi
    fi

    case "$st" in
      running)   RUNNING_COUNT=$(( RUNNING_COUNT + 1 )) ;;
      completed) COMPLETED_COUNT=$(( COMPLETED_COUNT + 1 )) ;;
      failed)    FAILED_COUNT=$(( FAILED_COUNT + 1 )) ;;
      stopped)   STOPPED_COUNT=$(( STOPPED_COUNT + 1 )) ;;
      lost)      LOST_COUNT=$(( LOST_COUNT + 1 )) ;;
    esac

    TOTAL_TOKENS=$(( TOTAL_TOKENS + W_TOK[$wi] ))

    if [[ -n "${W_PARENT[$wi]}" ]]; then
      W_DEPTH[$wi]=2
    elif [[ "${W_DEPTH[$wi]:-}" =~ ^[1-9][0-9]*$ ]]; then
      W_DEPTH[$wi]=$(( W_DEPTH[$wi] ))
    else
      W_DEPTH[$wi]=1
    fi
    W_BRANCH_TOK[$wi]="${W_TOK[$wi]}"
    W_KIDS_TOTAL[$wi]=0
    W_KIDS_DONE[$wi]=0
    W_KIDS_RUNNING[$wi]=0
    W_SM_INDEX[$wi]=0

    local r_mod="${W_MODEL[$wi]}"
    W_MODEL[$wi]="${r_mod##*/}"

    local r_started="${W_STARTED[$wi]}"
    local r_finished="${W_FINISHED[$wi]}"
    local el=0
    if [[ -n "$r_finished" && "$r_finished" =~ ^[0-9]+$ ]]; then
      el=$(( r_finished - r_started ))
    else
      el=$(( DATA_NOW - r_started ))
    fi
    (( el >= 0 )) || el=0
    W_ELAPSED[$wi]="$el"

    local raw_p="${W_PLAN_NAME[$wi]}"
    local p_name="(no plan)"
    if [[ -n "$raw_p" && "$raw_p" != "(no plan)" && "$raw_p" != "none" ]]; then
      local p_base="${raw_p##*/}"
      p_name="${p_base%.md}"
    fi
    W_PLAN_NAME[$wi]="$p_name"

    W_LAST_TYPE[$wi]=""
    W_LAST_TS[$wi]=""
    W_ASKING[$wi]=0
    W_ASK_H_IDX[$wi]=-1
    W_MSG_RECENT[$wi]=0
    W_DEPS[$wi]=""

    if [[ -z "${W_COST_STATUS[$wi]:-}" || "${W_COST_STATUS[$wi]:-}" == unknown ]]; then
      local est_m="${W_ACTUAL_MODEL[$wi]:-${W_MODEL[$wi]:-}}"
      local est_in="${W_TOK_IN[$wi]:-0}" est_cached="${W_TOK_CACHED[$wi]:-0}" est_out="${W_TOK_OUT[$wi]:-0}"
      if [[ -n "$est_m" ]] && (( est_in + est_out > 0 )); then
        (( est_in >= est_cached )) || est_cached=0
        cost_batch_input+="${wi}"$'\t'"${est_m}"$'\t'"${est_in}"$'\t'"${est_cached}"$'\t'"${est_out}"$'\n'
      fi
    fi

    wi=$(( wi + 1 ))
  done

  if [[ -n "$cost_batch_input" ]] && declare -F squad_cost_batch_estimate >/dev/null 2>&1; then
    local b_idx="" b_usd=""
    while IFS=$'\t' read -r b_idx b_usd; do
      if [[ "$b_idx" =~ ^[0-9]+$ && -n "$b_usd" ]]; then
        printf -v "W_COST[$b_idx]" '%.4f' "$b_usd" 2>/dev/null || W_COST[$b_idx]="$b_usd"
        W_COST_STATUS[$b_idx]="estimated"
      fi
    done < <(printf '%s' "$cost_batch_input" | squad_cost_batch_estimate)
  fi

  # Aggregate child counts and branch tokens into parent sub-managers
  wi=0
  while (( wi < TOTAL_WORKERS )); do
    local p_id="${W_PARENT[$wi]}"
    if [[ -n "$p_id" ]]; then
      local pi_w=0
      while (( pi_w < TOTAL_WORKERS )); do
        if [[ "${W_NAME[$pi_w]}" == "$p_id" ]]; then
          W_BRANCH_TOK[$pi_w]=$(( W_BRANCH_TOK[pi_w] + W_TOK[wi] ))
          W_KIDS_TOTAL[$pi_w]=$(( W_KIDS_TOTAL[pi_w] + 1 ))
          case "${W_STATE[$wi]}" in
            completed) W_KIDS_DONE[$pi_w]=$(( W_KIDS_DONE[pi_w] + 1 )) ;;
            running)   W_KIDS_RUNNING[$pi_w]=$(( W_KIDS_RUNNING[pi_w] + 1 )) ;;
          esac
          break
        fi
        pi_w=$(( pi_w + 1 ))
      done
    fi
    wi=$(( wi + 1 ))
  done

  # Parse history into H_* and match against workers
  local worker_lookup="|" worker_key="${all_managers}:$VIEW_MANAGER_ID" lookup_i
  for (( lookup_i=0; lookup_i<TOTAL_WORKERS; lookup_i++ )); do
    worker_lookup+="${W_NAME[$lookup_i]}:$lookup_i|"
    worker_key+="|${W_NAME[$lookup_i]}:${W_PARENT[$lookup_i]}"
  done
  local next_matching_key="$worker_key"$'\n'"$history_raw"
  if [[ "$matching_key" != "$next_matching_key" ]]; then
    H_TS=() H_FROM=() H_TO=() H_TYPE=() H_BODY=() H_TAIL=()
    local tail_idx=-1 tail_lines=0 raw_line
    while IFS= read -r raw_line; do
      [[ -n "$raw_line" ]] || continue
      sanitize_text "$raw_line"
      raw_line="$REPLY"
      if [[ ! "$raw_line" =~ $regex ]]; then
        # Continuation line of a multi-line message: keep the first few for previews.
        if (( tail_idx >= 0 && tail_lines < 12 )); then
          H_TAIL[$tail_idx]+="${raw_line}"$'\n'
          if [[ "${H_TYPE[$tail_idx]}" == "QUESTION" || "${H_TYPE[$tail_idx]}" == "ANSWER" ]]; then
            local cont="$raw_line"
            while [[ "$cont" == " "* ]]; do cont="${cont# }"; done
            if (( ${#H_BODY[$tail_idx]} < 1000 )); then
              H_BODY[$tail_idx]+=" ${cont}"
            fi
          fi
          tail_lines=$(( tail_lines + 1 ))
        fi
        continue
      fi
      tail_idx=-1
      tail_lines=0
      if [[ "$raw_line" =~ $regex ]]; then
        local h_ts="${BASH_REMATCH[1]}"
        local h_from="${BASH_REMATCH[2]}"
        local h_to="${BASH_REMATCH[3]}"
        local h_body="${BASH_REMATCH[4]}"
        classify_msg "$h_body"
        local h_type="$REPLY"

        local keep_msg=1
        if (( all_managers == 0 )); then
          keep_msg=0
          if [[ "$h_from" == "$VIEW_MANAGER_ID" || "$h_to" == "$VIEW_MANAGER_ID" ]]; then
            keep_msg=1
          else
            if [[ "$worker_lookup" == *"|$h_from:"* || "$worker_lookup" == *"|$h_to:"* ]]; then
              keep_msg=1
            fi
          fi
        fi

        if (( keep_msg == 1 )); then
          local h_idx="${#H_TS[@]}"
          H_TS[$h_idx]="$h_ts"
          H_FROM[$h_idx]="$h_from"
          H_TO[$h_idx]="$h_to"
          H_TYPE[$h_idx]="$h_type"
          H_BODY[$h_idx]="$h_body"
          H_TAIL[$h_idx]=""
          tail_idx="$h_idx"
        fi

        # Match against workers
        local endpoint other entry other_entry other_idx
        for endpoint in "$h_from" "$h_to"; do
          [[ "$worker_lookup" == *"|$endpoint:"* ]] || continue
          entry="${worker_lookup#*"|$endpoint:"}"
          wi="${entry%%|*}"
          local wn="${W_NAME[$wi]}" wp="${W_PARENT[$wi]}"
          other="$h_to"; [[ "$h_from" == "$wn" ]] || other="$h_from"
          local match_edge=1
          if [[ -n "$wp" ]]; then
            [[ "$other" == "$wp" ]] || match_edge=0
          elif [[ "$worker_lookup" == *"|$other:"* ]]; then
            other_entry="${worker_lookup#*"|$other:"}"
            other_idx="${other_entry%%|*}"
            [[ "${W_PARENT[$other_idx]}" != "$wn" ]] || match_edge=0
          fi
          if (( match_edge == 1 )); then
            W_LAST_TYPE[$wi]="$h_type"
            W_LAST_TS[$wi]="$h_ts"
            if [[ "$h_from" == "$wn" && "$h_type" == QUESTION ]]; then
              W_ASKING[$wi]=1
              W_ASK_TS[$wi]="$h_ts"
              W_ASK_H_IDX[$wi]="$h_idx"
            elif [[ "$h_from" != "$wn" && "$h_to" == "$wn" && "$h_type" == ANSWER ]]; then
              W_ASKING[$wi]=0
              W_ASK_TS[$wi]=""
              W_ASK_H_IDX[$wi]=-1
            fi
          fi
          [[ "$h_from" != "$h_to" ]] || break
        done

      fi
    done <<< "$history_raw"

    matching_key="$next_matching_key"
    C_LAST_TYPE=(${W_LAST_TYPE[@]+"${W_LAST_TYPE[@]}"}) C_LAST_TS=(${W_LAST_TS[@]+"${W_LAST_TS[@]}"})
    C_ASKING=(${W_ASKING[@]+"${W_ASKING[@]}"}) C_ASK_TS=(${W_ASK_TS[@]+"${W_ASK_TS[@]}"}) C_ASK_H_IDX=(${W_ASK_H_IDX[@]+"${W_ASK_H_IDX[@]}"})
  else
    W_LAST_TYPE=(${C_LAST_TYPE[@]+"${C_LAST_TYPE[@]}"}) W_LAST_TS=(${C_LAST_TS[@]+"${C_LAST_TS[@]}"})
    W_ASKING=(${C_ASKING[@]+"${C_ASKING[@]}"}) W_ASK_TS=(${C_ASK_TS[@]+"${C_ASK_TS[@]}"}) W_ASK_H_IDX=(${C_ASK_H_IDX[@]+"${C_ASK_H_IDX[@]}"})
  fi

  # Finalize worker edge info (Bug fix: terminal states show done/failed)
  wi=0
  while (( wi < TOTAL_WORKERS )); do
    if [[ "${W_STATE[$wi]}" != "running" ]]; then
      W_ASKING[$wi]=0
      W_ASK_TS[$wi]=""
      W_ASK_H_IDX[$wi]=-1
    elif (( W_ASKING[wi] == 1 )) && [[ -n "${W_ASK_TS[$wi]}" ]]; then
      rfc3339_to_epoch "${W_ASK_TS[$wi]}"
      local ask_ep="$REPLY"
      if (( ask_ep > 0 )); then
        local ask_age=$(( DATA_NOW - ask_ep ))
        (( ask_age >= 0 )) || ask_age=0
        W_ASK_AGE[$wi]="$ask_age"
      fi
    fi

    local mtype="${W_LAST_TYPE[$wi]}"
    case "${W_STATE[$wi]}" in
      completed)   mtype="done" ;;
      failed|lost) mtype="failed" ;;
      *)
        if [[ -z "$mtype" ]]; then
          mtype="brief"
        fi
        ;;
    esac
    case "$mtype" in
      brief)    W_EDGE_ARROW[$wi]="▼"; W_EDGE_TEXT[$wi]="brief";    W_EDGE_TYPE[$wi]="brief" ;;
      ANSWER)   W_EDGE_ARROW[$wi]="▼"; W_EDGE_TEXT[$wi]="ANSWER";   W_EDGE_TYPE[$wi]="ANSWER" ;;
      QUESTION) W_EDGE_ARROW[$wi]="▲"; W_EDGE_TEXT[$wi]="QUESTION"; W_EDGE_TYPE[$wi]="QUESTION" ;;
      done)     W_EDGE_ARROW[$wi]="▲"; W_EDGE_TEXT[$wi]="done";     W_EDGE_TYPE[$wi]="done" ;;
      failed)   W_EDGE_ARROW[$wi]="▲"; W_EDGE_TEXT[$wi]="failed";   W_EDGE_TYPE[$wi]="failed" ;;
    esac

    if (( use_color == 1 )) && [[ -n "${W_LAST_TS[$wi]}" ]]; then
      rfc3339_to_epoch "${W_LAST_TS[$wi]}"
      local msg_ep="$REPLY"
      if (( msg_ep > 0 && DATA_NOW - msg_ep >= 0 && DATA_NOW - msg_ep < 6 )); then
        W_MSG_RECENT[$wi]=1
      fi
    fi

    # Aggregate into plan
    local p_name="${W_PLAN_NAME[$wi]}"
    local pi=0 p_cnt="${#P_NAME[@]}" p_found=-1
    while (( pi < p_cnt )); do
      if [[ "${P_NAME[$pi]}" == "$p_name" ]]; then
        p_found="$pi"
        break
      fi
      pi=$(( pi + 1 ))
    done
    if (( p_found < 0 )); then
      p_found="$p_cnt"
      P_NAME[$p_found]="$p_name"
      P_FILE[$p_found]=""
      P_ACTIVE[$p_found]=0
      P_LAST_TS[$p_found]=0
      P_DONE_CNT[$p_found]=0
      P_FAIL_CNT[$p_found]=0
      P_TOK[$p_found]=0
      P_TASK_TOTAL[$p_found]=0
      P_TASK_DONE[$p_found]=0
      P_TOT_CNT[$p_found]=0
    fi
    if [[ -z "${P_FILE[$p_found]}" && -n "${W_PLAN_PATH[$wi]}" ]]; then
      resolve_plan_file "${W_PLAN_PATH[$wi]}"
      P_FILE[$p_found]="$REPLY"
    fi
    P_TOK[$p_found]=$(( P_TOK[p_found] + W_TOK[wi] ))

    P_TOT_CNT[$p_found]=$(( P_TOT_CNT[$p_found] + 1 ))
    if [[ "${W_STATE[$wi]}" == "running" ]] || (( W_ASKING[$wi] == 1 || W_KIDS_RUNNING[wi] > 0 )); then
      P_ACTIVE[$p_found]=1
    fi
    local act_ts="${W_STARTED[$wi]}"
    if [[ -n "${W_FINISHED[$wi]}" && "${W_FINISHED[$wi]}" =~ ^[0-9]+$ ]]; then
      if (( W_FINISHED[$wi] > act_ts )); then
        act_ts="${W_FINISHED[$wi]}"
      fi
    fi
    if (( act_ts > P_LAST_TS[$p_found] )); then
      P_LAST_TS[$p_found]="$act_ts"
    fi
    case "${W_STATE[$wi]}" in
      completed)   P_DONE_CNT[$p_found]=$(( P_DONE_CNT[$p_found] + 1 )) ;;
      failed|lost) P_FAIL_CNT[$p_found]=$(( P_FAIL_CNT[$p_found] + 1 )) ;;
    esac

    wi=$(( wi + 1 ))
  done

  # Parse ## Tasks from each resolved plan file for progress, dependencies, and pending tasks
  local p_cnt="${#P_NAME[@]}"
  local pi=0
  while (( pi < p_cnt )); do
    local p_file="${P_FILE[$pi]}"
    if [[ -n "$p_file" && -f "$p_file" && -r "$p_file" ]]; then
      local parsed_tasks
      parse_plan_tasks "$p_file"
      parsed_tasks="$REPLY"
      if [[ -n "$parsed_tasks" ]]; then
        local t_line
        while IFS= read -r t_line; do
          [[ -n "$t_line" ]] || continue
          local t_id="${t_line%%$'\t'*}"
          local t_rest="${t_line#*$'\t'}"
          local t_eng="${t_rest%%$'\t'*}"
          local t_deps="${t_rest#*$'\t'}"
          [[ -n "$t_id" ]] || continue

          P_TASK_TOTAL[$pi]=$(( P_TASK_TOTAL[pi] + 1 ))
          local matched_w=-1
          wi=0
          while (( wi < TOTAL_WORKERS )); do
            if [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi]}" && "${W_NAME[$wi]}" == "$t_id" ]]; then
              matched_w="$wi"
              break
            fi
            wi=$(( wi + 1 ))
          done
          if (( matched_w >= 0 )); then
            W_DEPS[$matched_w]="$t_deps"
            if [[ "${W_STATE[$matched_w]}" == "completed" && "${W_VERIFY[$matched_w]}" != "fail" && "${W_VERIFY[$matched_w]}" != "timeout" ]]; then
              P_TASK_DONE[$pi]=$(( P_TASK_DONE[pi] + 1 ))
            fi
          else
            local pt_idx="${#PT_ID[@]}"
            PT_PLAN[$pt_idx]="$pi"
            PT_ID[$pt_idx]="$t_id"
            PT_ENGINE[$pt_idx]="$t_eng"
            PT_DEPS[$pt_idx]="$t_deps"
          fi
        done <<< "$parsed_tasks"
      fi
    fi
    pi=$(( pi + 1 ))
  done
  # Build MANAGERS_LIST
  MANAGERS_LIST=()
  if (( all_managers == 0 )); then
    MANAGERS_LIST=("$VIEW_MANAGER_ID")
  else
    local m_act=()
    wi=0
    while (( wi < TOTAL_WORKERS )); do
      local wm="${W_MGR[$wi]}"
      [[ -n "$wm" ]] || wm="$INFERRED_MANAGER_ID"
      local m_idx=-1
      local mi=0
      while (( mi < ${#MANAGERS_LIST[@]} )); do
        if [[ "${MANAGERS_LIST[$mi]}" == "$wm" ]]; then
          m_idx="$mi"
          break
        fi
        mi=$(( mi + 1 ))
      done
      local w_act="${W_STARTED[$wi]}"
      if [[ -n "${W_FINISHED[$wi]}" && "${W_FINISHED[$wi]}" =~ ^[0-9]+$ ]]; then
        (( W_FINISHED[wi] > w_act )) && w_act="${W_FINISHED[$wi]}"
      fi
      if (( m_idx < 0 )); then
        m_idx="${#MANAGERS_LIST[@]}"
        MANAGERS_LIST[$m_idx]="$wm"
        m_act[$m_idx]="$w_act"
      else
        if (( w_act > m_act[m_idx] )); then
          m_act[$m_idx]="$w_act"
        fi
      fi
      wi=$(( wi + 1 ))
    done
    local m_cnt="${#MANAGERS_LIST[@]}"
    local mi=1
    while (( mi < m_cnt )); do
      local key_m="${MANAGERS_LIST[$mi]}"
      local key_a="${m_act[$mi]}"
      local mj=$(( mi - 1 ))
      while (( mj >= 0 )); do
        if (( key_a > m_act[mj] )); then
          MANAGERS_LIST[$(( mj + 1 ))]="${MANAGERS_LIST[$mj]}"
          m_act[$(( mj + 1 ))]="${m_act[$mj]}"
          mj=$(( mj - 1 ))
        else
          break
        fi
      done
      MANAGERS_LIST[$(( mj + 1 ))]="$key_m"
      m_act[$(( mj + 1 ))]="$key_a"
      mi=$(( mi + 1 ))
    done
    if (( ${#MANAGERS_LIST[@]} == 0 )); then
      MANAGERS_LIST=("$INFERRED_MANAGER_ID")
    fi
  fi

  # Rank plans: plans with running/asking worker first, then newest activity, then name
  local p_cnt="${#P_NAME[@]}"
  local pi=0
  while (( pi < p_cnt )); do
    P_ORDER[$pi]="$pi"
    pi=$(( pi + 1 ))
  done

  local i=1
  while (( i < p_cnt )); do
    local key_p="${P_ORDER[$i]}"
    local j=$(( i - 1 ))
    while (( j >= 0 )); do
      local cmp_p="${P_ORDER[$j]}"
      local swap=0
      if (( P_ACTIVE[$key_p] > P_ACTIVE[$cmp_p] )); then
        swap=1
      elif (( P_ACTIVE[$key_p] == P_ACTIVE[$cmp_p] )); then
        if (( P_LAST_TS[$key_p] > P_LAST_TS[$cmp_p] )); then
          swap=1
        elif (( P_LAST_TS[$key_p] == P_LAST_TS[$cmp_p] )) && [[ "${P_NAME[$key_p]}" < "${P_NAME[$cmp_p]}" ]]; then
          swap=1
        fi
      fi
      if (( swap == 1 )); then
        P_ORDER[$(( j + 1 ))]="${P_ORDER[$j]}"
        j=$(( j - 1 ))
      else
        break
      fi
    done
    P_ORDER[$(( j + 1 ))]="$key_p"
    i=$(( i + 1 ))
  done

  # Assign 1-based zoom indices to sub-managers in plan & graph visual order
  local rank=0
  while (( rank < p_cnt )); do
    local pi_ord="${P_ORDER[$rank]}"
    local sm_pw=()
    wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi_ord]}" && -z "${W_PARENT[$wi]}" ]]; then
        if [[ "${W_ROLE[$wi]}" == "sub-manager" ]] || (( W_KIDS_TOTAL[wi] > 0 )); then
          sm_pw[${#sm_pw[@]}]="$wi"
        fi
      fi
      wi=$(( wi + 1 ))
    done
    local sm_cnt="${#sm_pw[@]}"
    local a=1
    while (( a < sm_cnt )); do
      local kw="${sm_pw[$a]}"
      local k_act=0
      [[ "${W_STATE[$kw]}" == "running" || "${W_ASKING[$kw]}" == "1" ]] || (( W_KIDS_RUNNING[kw] > 0 )) && k_act=1
      local b=$(( a - 1 ))
      while (( b >= 0 )); do
        local cw="${sm_pw[$b]}"
        local c_act=0
        [[ "${W_STATE[$cw]}" == "running" || "${W_ASKING[$cw]}" == "1" ]] || (( W_KIDS_RUNNING[cw] > 0 )) && c_act=1
        local swap=0
        if (( k_act > c_act )); then
          swap=1
        elif (( k_act == c_act )); then
          if (( k_act == 1 )); then
            (( W_STARTED[kw] < W_STARTED[cw] )) && swap=1
          else
            (( W_STARTED[kw] > W_STARTED[cw] )) && swap=1
          fi
        fi
        if (( swap == 1 )); then
          sm_pw[$(( b + 1 ))]="${sm_pw[$b]}"
          b=$(( b - 1 ))
        else
          break
        fi
      done
      sm_pw[$(( b + 1 ))]="$kw"
      a=$(( a + 1 ))
    done
    local si=0
    while (( si < sm_cnt )); do
      local sw="${sm_pw[$si]}"
      local z_idx=$(( ${#SM_LIST[@]} + 1 ))
      SM_LIST[${#SM_LIST[@]}]="$sw"
      W_SM_INDEX[$sw]="$z_idx"
      si=$(( si + 1 ))
    done
    rank=$(( rank + 1 ))
  done
}

# Format expanded or collapsed plan header into REPLY, scoped to zoom_target when set.
format_plan_header_line() {
  local pi="$1" columns="$2" collapsed="${3:-0}"
  local plan_tok="${P_TOK[$pi]}"
  local plan_done="${P_DONE_CNT[$pi]}"
  local plan_fail="${P_FAIL_CNT[$pi]}"
  local t_done="${P_TASK_DONE[$pi]}"
  local t_tot="${P_TASK_TOTAL[$pi]}"

  if [[ -n "$zoom_target" ]]; then
    plan_tok=0
    plan_done=0
    plan_fail=0
    t_tot=0
    t_done=0
    local wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi]}" && "${W_PARENT[$wi]}" == "$zoom_target" ]]; then
        plan_tok=$(( plan_tok + W_TOK[wi] ))
        case "${W_STATE[$wi]}" in
          completed)   plan_done=$(( plan_done + 1 )) ;;
          failed|lost) plan_fail=$(( plan_fail + 1 )) ;;
        esac
      fi
      wi=$(( wi + 1 ))
    done
  fi

  local plain
  if (( collapsed == 1 )); then
    plain="▸ Plan ${P_NAME[$pi]}"
  else
    plain="Plan ${P_NAME[$pi]}"
  fi
  if (( t_tot > 0 )); then
    plain="${plain} · ${t_done}/${t_tot} tasks"
  fi
  if (( plan_tok > 0 )); then
    fmt_human_count "$plan_tok"
    plain="${plain} · ${REPLY} tok"
  fi
  if (( collapsed == 1 )); then
    local age=$(( DATA_NOW - P_LAST_TS[pi] ))
    fmt_elapsed "$age"
    plain="${plain} · ✓${plan_done} ✗${plan_fail} · last ${REPLY} ago"
  fi
  trunc_str "$plain" "$columns"
}

format_collapsed_plan_line() {
  local pi="$1" columns="$2"
  format_plan_header_line "$pi" "$columns" 1
  if [[ -n "$dim" ]]; then
    REPLY="${dim}${REPLY}${reset}"
  fi
}

# Keep alternate views grouped without reloading or renumbering worker data.
build_manager_diagrams() {
  local renderer="$1" columns="$2" budget="$3"
  local blocks=("" "" "" "") count=0 diagram_manager manager_label
  local per_manager=$(( budget / ${#MANAGERS_LIST[@]} - 1 ))
  (( per_manager >= 1 )) || per_manager=1
  for diagram_manager in "${MANAGERS_LIST[@]}"; do
    trunc_str "Manager ${diagram_manager}" "$columns"
    manager_label="$REPLY"$'\n'
    local MANAGER_ID="$diagram_manager"
    "$renderer" "$columns" "$per_manager"
    blocks[0]+="${manager_label}${DIAG_T0}"
    blocks[1]+="${manager_label}${DIAG_T1}"
    blocks[2]+="${manager_label}${DIAG_T2}"
    blocks[3]+="${manager_label}${DIAG_T3}"
    count=$(( count + DIAG_LINE_COUNT + 1 ))
  done
  DIAG_T0="${blocks[0]}"; DIAG_T1="${blocks[1]}"
  DIAG_T2="${blocks[2]}"; DIAG_T3="${blocks[3]}"
  DIAG_LINE_COUNT="$count"
}

# Build tree diagram lines into DIAG_T0..DIAG_T3 and DIAG_LINE_COUNT
build_tree_diagram() {
  if (( all_managers == 1 )) && [[ -z "${diagram_manager:-}" && -z "$zoom_target" ]]; then
    build_manager_diagrams build_tree_diagram "$1" "$2"
    return
  fi
  local columns="$1" diag_budget="$2"
  DIAG_T0=""
  DIAG_T1=""
  DIAG_T2=""
  DIAG_T3=""
  DIAG_LINE_COUNT=0

  local max_w_len=6 max_em_len=0
  local wi=0
  while (( wi < TOTAL_WORKERS )); do
    local wn="${W_NAME[$wi]}"
    local w_eff_len="${#wn}"
    if [[ -z "$zoom_target" && -n "${W_PARENT[$wi]}" ]]; then
      w_eff_len=$(( w_eff_len + 3 ))
    fi
    (( w_eff_len > max_w_len )) && max_w_len="$w_eff_len"
    fmt_eng_mod "${W_ENGINE[$wi]}" "${W_MODEL[$wi]}"
    if [[ -n "${W_MODEL_TIER[$wi]}" ]]; then
      REPLY="${REPLY} · ${W_MODEL_TIER[$wi]}"
    fi
    trunc_str "$REPLY" 42
    (( ${#REPLY} > max_em_len )) && max_em_len="${#REPLY}"
    wi=$(( wi + 1 ))
  done
  if [[ -z "$zoom_target" ]]; then
    local pt_i=0 pt_cnt="${#PT_ID[@]}"
    while (( pt_i < pt_cnt )); do
      local pt_len="${#PT_ID[$pt_i]}"
      (( pt_len > max_w_len )) && max_w_len="$pt_len"
      if [[ -n "${PT_ENGINE[$pt_i]}" ]]; then
        (( ${#PT_ENGINE[$pt_i]} > max_em_len )) && max_em_len="${#PT_ENGINE[$pt_i]}"
      fi
      pt_i=$(( pt_i + 1 ))
    done
  fi

  local plan_list=()
  local raw_p_cnt="${#P_ORDER[@]}"
  local r_i=0
  while (( r_i < raw_p_cnt )); do
    local cand_pi="${P_ORDER[$r_i]}"
    if [[ -n "$zoom_target" || -n "${diagram_manager:-}" ]]; then
      local has_z=0
      wi=0
      while (( wi < TOTAL_WORKERS )); do
        if [[ -z "${diagram_manager:-}" || "${W_MGR[$wi]}" == "$diagram_manager" ]] && [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$cand_pi]}" ]] && \
           [[ -z "$zoom_target" || "${W_PARENT[$wi]}" == "$zoom_target" || "${W_NAME[$wi]}" == "$zoom_target" ]]; then
          has_z=1
          break
        fi
        wi=$(( wi + 1 ))
      done
      (( has_z == 1 )) && plan_list[${#plan_list[@]}]="$cand_pi"
    else
      plan_list[${#plan_list[@]}]="$cand_pi"
    fi
    r_i=$(( r_i + 1 ))
  done

  local p_cnt="${#plan_list[@]}"
  local num_expanded="$p_cnt"
  (( num_expanded > 2 )) && num_expanded=2
  if (( expand_earlier == 1 && num_expanded == 2 )); then
    local p0="${plan_list[0]}" p0_items=0
    wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ -z "${diagram_manager:-}" || "${W_MGR[$wi]}" == "$diagram_manager" ]] && [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$p0]}" ]]; then
        if [[ -n "$zoom_target" ]]; then
          [[ "${W_PARENT[$wi]}" == "$zoom_target" ]] && p0_items=$(( p0_items + 1 ))
        else
          p0_items=$(( p0_items + 1 ))
        fi
      fi
      wi=$(( wi + 1 ))
    done
    if [[ -z "$zoom_target" ]]; then
      local pt_i=0 pt_cnt="${#PT_ID[@]}"
      while (( pt_i < pt_cnt )); do
        (( PT_PLAN[pt_i] == p0 )) && p0_items=$(( p0_items + 1 ))
        pt_i=$(( pt_i + 1 ))
      done
    fi
    local half_avail=$(( (diag_budget - (p_cnt - 2)) / 2 - 2 ))
    if (( p0_items > half_avail && p0_items > 4 )); then
      num_expanded=1
    fi
  fi
  local collapsed_cnt=$(( p_cnt - num_expanded ))

  # Check how many worker lines each expanded plan can show within diag_budget
  local avail_for_expanded=$(( diag_budget - collapsed_cnt ))
  (( avail_for_expanded >= 4 )) || avail_for_expanded=4

  local rank=0
  while (( rank < p_cnt )); do
    local pi="${plan_list[$rank]}"
    if (( rank >= num_expanded )); then
      format_collapsed_plan_line "$pi" "$columns"
      DIAG_T0+="${REPLY}"$'\n'
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
      rank=$(( rank + 1 ))
      continue
    fi

    # Collect top-level workers in this plan sorted by started ascending
    local d1_w=()
    wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ -z "${diagram_manager:-}" || "${W_MGR[$wi]}" == "$diagram_manager" ]] && [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi]}" ]]; then
        if [[ -n "$zoom_target" ]]; then
          if [[ "${W_PARENT[$wi]}" == "$zoom_target" ]]; then
            d1_w[${#d1_w[@]}]="$wi"
          fi
        elif [[ -z "${W_PARENT[$wi]}" ]]; then
          d1_w[${#d1_w[@]}]="$wi"
        fi
      fi
      wi=$(( wi + 1 ))
    done
    local d1_cnt="${#d1_w[@]}"
    local a=1
    while (( a < d1_cnt )); do
      local kw="${d1_w[$a]}"
      local b=$(( a - 1 ))
      while (( b >= 0 )); do
        local cw="${d1_w[$b]}"
        if (( W_STARTED[kw] < W_STARTED[cw] )); then
          d1_w[$(( b + 1 ))]="${d1_w[$b]}"
          b=$(( b - 1 ))
        else
          break
        fi
      done
      d1_w[$(( b + 1 ))]="$kw"
      a=$(( a + 1 ))
    done

    local rem_exp=$(( num_expanded - rank ))
    local plan_budget=$(( avail_for_expanded / rem_exp ))
    local max_lines_budget=$(( plan_budget - 2 ))
    (( max_lines_budget >= 1 )) || max_lines_budget=1
    local max_d1_show="$max_lines_budget"
    if (( expand_earlier == 0 && max_d1_show > 4 )); then
      max_d1_show=4
    fi

    # Build ordered list of (worker_idx_or_pending, rel_depth) for display
    local pw=()
    local pw_rel_depth=()
    local d1_idx=0
    while (( d1_idx < d1_cnt )); do
      local w_top="${d1_w[$d1_idx]}"
      pw[${#pw[@]}]="$w_top"
      pw_rel_depth[${#pw_rel_depth[@]}]=1
      if [[ -z "$zoom_target" ]]; then
        local kids=()
        wi=0
        while (( wi < TOTAL_WORKERS )); do
          if [[ "${W_PARENT[$wi]}" == "${W_NAME[$w_top]}" ]]; then
            kids[${#kids[@]}]="$wi"
          fi
          wi=$(( wi + 1 ))
        done
        local k_cnt="${#kids[@]}"
        local ka=1
        while (( ka < k_cnt )); do
          local kkw="${kids[$ka]}"
          local kb=$(( ka - 1 ))
          while (( kb >= 0 )); do
            local kcw="${kids[$kb]}"
            if (( W_STARTED[kkw] < W_STARTED[kcw] )); then
              kids[$(( kb + 1 ))]="${kids[$kb]}"
              kb=$(( kb - 1 ))
            else
              break
            fi
          done
          kids[$(( kb + 1 ))]="$kkw"
          ka=$(( ka + 1 ))
        done
        local ki=0
        while (( ki < k_cnt )); do
          pw[${#pw[@]}]="${kids[$ki]}"
          pw_rel_depth[${#pw_rel_depth[@]}]=2
          ki=$(( ki + 1 ))
        done
      fi
      d1_idx=$(( d1_idx + 1 ))
    done
    if [[ -z "$zoom_target" ]]; then
      local pt_i=0 pt_cnt="${#PT_ID[@]}"
      while (( pt_i < pt_cnt )); do
        if (( PT_PLAN[pt_i] == pi )); then
          pw[${#pw[@]}]=$(( TOTAL_WORKERS + pt_i ))
          pw_rel_depth[${#pw_rel_depth[@]}]=1
        fi
        pt_i=$(( pt_i + 1 ))
      done
    fi

    local pw_cnt="${#pw[@]}"
    local show_cnt=0
    local shown_d1=0
    local scan_i=0
    while (( scan_i < pw_cnt )); do
      if (( pw_rel_depth[scan_i] == 1 )); then
        if (( shown_d1 >= max_d1_show )); then
          break
        fi
        shown_d1=$(( shown_d1 + 1 ))
      fi
      if (( show_cnt >= max_lines_budget )); then
        break
      fi
      show_cnt=$(( show_cnt + 1 ))
      scan_i=$(( scan_i + 1 ))
    done
    local rest_cnt=$(( pw_cnt - show_cnt ))
    if (( rest_cnt > 0 && 2 + show_cnt + 1 > plan_budget && show_cnt > 1 )); then
      show_cnt=$(( show_cnt - 1 ))
      rest_cnt=$(( pw_cnt - show_cnt ))
    fi

    format_plan_header_line "$pi" "$columns" 0
    local plan_line="$REPLY"
    DIAG_T0+="${plan_line}"$'\n'
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))

    local tree_root_id="$MANAGER_ID"
    [[ -n "$zoom_target" ]] && tree_root_id="$zoom_target"
    local mgr_plain="  ${tree_root_id}"
    (( ${#mgr_plain} <= columns )) || mgr_plain="${mgr_plain:0:$columns}"
    if [[ -n "$c_manager" ]]; then
      DIAG_T0+="  ${c_manager}${mgr_plain:2}${reset}"$'\n'
    else
      DIAG_T0+="${mgr_plain}"$'\n'
    fi
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))

    local idx=0
    while (( idx < show_cnt )); do
      local w="${pw[$idx]}"
      local r_depth="${pw_rel_depth[$idx]}"
      local branch
      if (( r_depth == 2 )); then
        local is_last_kid=1
        if (( idx + 1 < show_cnt && pw_rel_depth[idx + 1] == 2 )); then
          is_last_kid=0
        fi
        if (( is_last_kid == 1 )); then
          branch="      └─▶ "
        else
          branch="      ├─▶ "
        fi
        pad_str "${W_NAME[$w]}" $(( max_w_len - 3 + 2 ))
      else
        local has_more_d1=0
        local look=$(( idx + 1 ))
        while (( look < show_cnt )); do
          if (( pw_rel_depth[look] == 1 )); then
            has_more_d1=1
            break
          fi
          look=$(( look + 1 ))
        done
        if (( has_more_d1 == 0 )); then
          branch="   └─▶ "
        else
          branch="   ├─▶ "
        fi
        if (( w >= TOTAL_WORKERS )); then
          local pt_i=$(( w - TOTAL_WORKERS ))
          pad_str "${PT_ID[$pt_i]}" $(( max_w_len + 2 ))
        else
          pad_str "${W_NAME[$w]}" $(( max_w_len + 2 ))
        fi
      fi
      local worker_col="$REPLY"

      if (( w >= TOTAL_WORKERS )); then
        local pt_i=$(( w - TOTAL_WORKERS ))
        fmt_eng_mod "${PT_ENGINE[$pt_i]}" ""
        trunc_str "$REPLY" 42
        pad_str "$REPLY" $(( max_em_len + 2 ))
        local eng_mod_col="$REPLY"

        resolve_worker_state -1 "pending" 999
        local state_plain="$ST_PLAIN"
        if (( ${#state_plain} < 12 )); then
          pad_str "$state_plain" 12
          state_plain="$REPLY"
        else
          state_plain="${state_plain} "
        fi
        local tail_part=""
        if [[ -n "${PT_DEPS[$pt_i]}" ]]; then
          tail_part="after ${PT_DEPS[$pt_i]}"
        fi
        local row_plain="${branch}${worker_col}${eng_mod_col}${state_plain}${tail_part}"
        (( ${#row_plain} <= columns )) || row_plain="${row_plain:0:$columns}"
        local row_display="$row_plain"
        if [[ -n "$dim" ]]; then
          row_display="${dim}${row_plain}${reset}"
        fi
        DIAG_T0+="${row_display}"$'\n'
        DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
        idx=$(( idx + 1 ))
        continue
      fi

      fmt_eng_mod "${W_ENGINE[$w]}" "${W_MODEL[$w]}"
      if [[ -n "${W_MODEL_TIER[$w]}" ]]; then
        REPLY="${REPLY} · ${W_MODEL_TIER[$w]}"
      fi
      trunc_str "$REPLY" 42
      pad_str "$REPLY" $(( max_em_len + 2 ))
      local eng_mod_col="$REPLY"

      local eff_state="${W_STATE[$w]}"
      if (( r_depth == 1 && W_KIDS_RUNNING[w] > 0 )); then
        eff_state="running"
      fi

      resolve_worker_state "$w" "$eff_state" 999
      local state_plain="$ST_PLAIN" state_disp="$ST_DISP" state_color="$ST_COLOR"
      if (( ${#state_plain} < 12 )); then
        pad_str "$state_plain" 12
        state_plain="$REPLY"
        if (( ST_IS_SPIN == 1 )); then
          state_disp="${state_plain/⠋/@@SPIN@@}"
        else
          state_disp="$state_plain"
        fi
      else
        state_plain="${state_plain} "
        state_disp="${state_disp} "
      fi

      fmt_elapsed "${W_ELAPSED[$w]}"
      local elapsed_text="$REPLY"
      local tail_part="$elapsed_text"
      local disp_tok="${W_TOK[$w]}"
      if (( r_depth == 1 && W_BRANCH_TOK[w] > disp_tok )); then
        disp_tok="${W_BRANCH_TOK[$w]}"
      fi
      if (( disp_tok > 0 )); then
        fmt_human_count "$disp_tok"
        tail_part="${tail_part}  ${REPLY} tok"
      fi
      if (( W_ROUND[w] > 1 )); then
        tail_part="${tail_part}  round ${W_ROUND[$w]} (${W_ROUND_REASON[$w]})"
      fi
      if [[ -n "${W_SCOPE_VIOLATION[$w]}" ]]; then
        tail_part="${tail_part}  scope!"
      fi
      if [[ -n "${W_MERGE_STATE[$w]}" ]]; then
        tail_part="${tail_part}  ${W_MERGE_STATE[$w]}"
      fi
      if [[ -n "${W_DEPS[$w]}" ]]; then
        tail_part="${tail_part}  after ${W_DEPS[$w]}"
      fi
      if [[ "${W_STATE[$w]}" == "running" ]]; then
        if [[ -n "${W_OUT_AGE[$w]}" ]]; then
          fmt_elapsed "${W_OUT_AGE[$w]}"
          tail_part="${tail_part}  ${REPLY} ago"
        fi
        if [[ -n "${W_ACTIVITY[$w]}" ]]; then
          tail_part="${tail_part}  ${W_ACTIVITY[$w]}"
        fi
      fi

      local prefix_plain="${branch}${worker_col}${eng_mod_col}"
      local row_plain="${prefix_plain}${state_plain}${tail_part}"
      local row_display
      if (( ${#row_plain} <= columns )); then
        if [[ -n "$state_color" ]]; then
          row_display="${prefix_plain}${state_color}${state_disp}${reset}${tail_part}"
        else
          row_display="${prefix_plain}${state_disp}${tail_part}"
        fi
      elif (( ${#prefix_plain} + ${#state_plain} <= columns )); then
        local rem_tail=$(( columns - ${#prefix_plain} - ${#state_plain} ))
        local tail_trunc="${tail_part:0:$rem_tail}"
        if [[ -n "$state_color" ]]; then
          row_display="${prefix_plain}${state_color}${state_disp}${reset}${tail_trunc}"
        else
          row_display="${prefix_plain}${state_disp}${tail_trunc}"
        fi
      elif (( ${#prefix_plain} < columns )); then
        local rem_state=$(( columns - ${#prefix_plain} ))
        local state_trunc="${state_plain:0:$rem_state}"
        if [[ "$state_disp" != "$state_plain" ]]; then
          state_trunc="${state_trunc/⠋/@@SPIN@@}"
        fi
        if [[ -n "$state_color" ]]; then
          row_display="${prefix_plain}${state_color}${state_trunc}${reset}"
        else
          row_display="${prefix_plain}${state_trunc}"
        fi
      else
        row_display="${prefix_plain:0:$columns}"
      fi

      DIAG_T0+="${row_display}"$'\n'
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
      idx=$(( idx + 1 ))
    done

    if (( rest_cnt > 0 )); then
      local r_done=0 r_fail=0 r_pend=0
      while (( idx < pw_cnt )); do
        local rw="${pw[$idx]}"
        if (( rw >= TOTAL_WORKERS )); then
          r_pend=$(( r_pend + 1 ))
        else
          case "${W_STATE[$rw]}" in
            completed)   r_done=$(( r_done + 1 )) ;;
            failed|lost) r_fail=$(( r_fail + 1 )) ;;
          esac
        fi
        idx=$(( idx + 1 ))
      done
      local sum_plain="   +${rest_cnt} earlier · ✓${r_done} ✗${r_fail}"
      if (( r_pend > 0 )); then
        sum_plain="${sum_plain} ○${r_pend}"
      fi
      trunc_str "$sum_plain" "$columns"
      if [[ -n "$dim" ]]; then
        DIAG_T0+="${dim}${REPLY}${reset}"$'\n'
      else
        DIAG_T0+="${REPLY}"$'\n'
      fi
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
    fi

    avail_for_expanded=$(( avail_for_expanded - (2 + show_cnt + (rest_cnt > 0 ? 1 : 0)) ))
    rank=$(( rank + 1 ))
  done

  DIAG_T1="$DIAG_T0"
  DIAG_T2="$DIAG_T0"
  DIAG_T3="$DIAG_T0"
}

# Build graph diagram lines into DIAG_T0..DIAG_T3 and DIAG_LINE_COUNT
build_graph_diagram() {
  if (( all_managers == 1 )) && [[ -z "${diagram_manager:-}" && -z "$zoom_target" ]]; then
    build_manager_diagrams build_graph_diagram "$1" "$2"
    return
  fi
  local columns="$1" diag_budget="$2"
  if (( columns < 20 )); then
    build_tree_diagram "$columns" "$diag_budget"
    return
  fi

  DIAG_T0=""
  DIAG_T1=""
  DIAG_T2=""
  DIAG_T3=""
  DIAG_LINE_COUNT=0

  local min_inner_w=16 min_content_w=14
  if (( columns <= 60 )); then
    min_inner_w=12
    min_content_w=11
  fi
  local min_box_w=$(( min_inner_w + 2 ))
  local gap=2
  local per_row=$(( (columns + gap) / (min_box_w + gap) ))
  (( per_row >= 1 )) || per_row=1
  (( per_row <= 4 )) || per_row=4

  local avail_box_w=$(( (columns - (per_row - 1) * gap) / per_row ))
  local inner_w=$(( avail_box_w - 2 ))
  (( inner_w >= min_inner_w )) || inner_w="$min_inner_w"
  (( inner_w <= 28 )) || inner_w=28
  local content_w=$(( inner_w - 2 ))
  if (( inner_w == min_inner_w )); then
    content_w="$min_content_w"
  fi
  local box_w=$(( inner_w + 2 ))
  local half_box=$(( box_w / 2 ))

  local full_bars="${DASHES_PAD:0:$inner_w}"
  local left_bars="${DASHES_PAD:0:$(( half_box - 1 ))}"
  local right_bars="${DASHES_PAD:0:$(( inner_w - half_box ))}"
  local d_full_bars="${DOUBLE_DASHES_PAD:0:$inner_w}"
  local d_left_bars="${DOUBLE_DASHES_PAD:0:$(( half_box - 1 ))}"
  local d_right_bars="${DOUBLE_DASHES_PAD:0:$(( inner_w - half_box ))}"

  local plan_list=()
  local raw_p_cnt="${#P_ORDER[@]}"
  local r_i=0
  while (( r_i < raw_p_cnt )); do
    local cand_pi="${P_ORDER[$r_i]}"
    local has_nodes=0
    local wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ -z "${diagram_manager:-}" || "${W_MGR[$wi]}" == "$diagram_manager" ]] && [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$cand_pi]}" ]]; then
        if [[ -n "$zoom_target" ]]; then
          if [[ -z "$zoom_target" || "${W_PARENT[$wi]}" == "$zoom_target" || "${W_NAME[$wi]}" == "$zoom_target" ]]; then
            has_nodes=1
            break
          fi
        elif [[ -z "${W_PARENT[$wi]}" ]]; then
          has_nodes=1
          break
        fi
      fi
      wi=$(( wi + 1 ))
    done
    (( has_nodes == 1 )) && plan_list[${#plan_list[@]}]="$cand_pi"
    r_i=$(( r_i + 1 ))
  done

  local p_cnt="${#plan_list[@]}"
  local num_expanded="$p_cnt"
  (( num_expanded > 2 )) && num_expanded=2

  # Pre-collect sorted workers per plan: running/asking first, then most recent finished
  # Calculate height needed for 2 expanded plans vs 1 expanded plan (Rule 1 & 2)
  local exp_heights=()
  local rank=0
  while (( rank < p_cnt )); do
    local pi="${plan_list[$rank]}"
    local cnt=0 wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ -z "${diagram_manager:-}" || "${W_MGR[$wi]}" == "$diagram_manager" ]] && [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi]}" ]]; then
        if [[ -n "$zoom_target" ]]; then
          [[ "${W_PARENT[$wi]}" == "$zoom_target" ]] && cnt=$(( cnt + 1 ))
        elif [[ -z "${W_PARENT[$wi]}" ]]; then
          cnt=$(( cnt + 1 ))
        fi
      fi
      wi=$(( wi + 1 ))
    done
    if (( cnt > per_row )); then
      exp_heights[$rank]=14
    else
      exp_heights[$rank]=13
    fi
    rank=$(( rank + 1 ))
  done

  if (( num_expanded == 2 )); then
    local needed=$(( exp_heights[0] + exp_heights[1] + (p_cnt - 2) ))
    if (( needed > diag_budget )); then
      num_expanded=1
    fi
  fi
  if (( num_expanded == 1 && p_cnt >= 1 )); then
    local needed1=$(( exp_heights[0] + (p_cnt - 1) ))
    if (( needed1 > diag_budget && diag_budget < 13 )); then
      num_expanded=0
    fi
  fi

  rank=0
  while (( rank < p_cnt )); do
    local pi="${plan_list[$rank]}"
    if (( rank >= num_expanded )); then
      format_collapsed_plan_line "$pi" "$columns"
      local col_line="${REPLY}"$'\n'
      DIAG_T0+="$col_line"
      DIAG_T1+="$col_line"
      DIAG_T2+="$col_line"
      DIAG_T3+="$col_line"
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
      rank=$(( rank + 1 ))
      continue
    fi

    # Collect workers for this plan
    local pw=()
    local wi=0
    while (( wi < TOTAL_WORKERS )); do
      if [[ -z "${diagram_manager:-}" || "${W_MGR[$wi]}" == "$diagram_manager" ]] && [[ "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi]}" ]]; then
        if [[ -n "$zoom_target" ]]; then
          if [[ "${W_PARENT[$wi]}" == "$zoom_target" ]]; then
            pw[${#pw[@]}]="$wi"
          fi
        elif [[ -z "${W_PARENT[$wi]}" ]]; then
          pw[${#pw[@]}]="$wi"
        fi
      fi
      wi=$(( wi + 1 ))
    done
    local pw_cnt="${#pw[@]}"

    # Sort workers: active (running/asking) first by started asc, then finished by started desc
    local a=1
    while (( a < pw_cnt )); do
      local kw="${pw[$a]}"
      local k_act=0
      [[ "${W_STATE[$kw]}" == "running" || "${W_ASKING[$kw]}" == "1" ]] || (( W_KIDS_RUNNING[kw] > 0 )) && k_act=1
      local b=$(( a - 1 ))
      while (( b >= 0 )); do
        local cw="${pw[$b]}"
        local c_act=0
        [[ "${W_STATE[$cw]}" == "running" || "${W_ASKING[$cw]}" == "1" ]] || (( W_KIDS_RUNNING[cw] > 0 )) && c_act=1
        local swap=0
        if (( k_act > c_act )); then
          swap=1
        elif (( k_act == c_act )); then
          if (( k_act == 1 )); then
            (( W_STARTED[kw] < W_STARTED[cw] )) && swap=1
          else
            (( W_STARTED[kw] > W_STARTED[cw] )) && swap=1
          fi
        fi
        if (( swap == 1 )); then
          pw[$(( b + 1 ))]="${pw[$b]}"
          b=$(( b - 1 ))
        else
          break
        fi
      done
      pw[$(( b + 1 ))]="$kw"
      a=$(( a + 1 ))
    done

    local row_cnt="$pw_cnt"
    (( row_cnt > per_row )) && row_cnt="$per_row"
    local rest_cnt=$(( pw_cnt - row_cnt ))

    format_plan_header_line "$pi" "$columns"
    local plan_line="$REPLY"
    (( ${#plan_line} <= columns )) || plan_line="${plan_line:0:$columns}"
    DIAG_T0+="${plan_line}"$'\n'
    DIAG_T1+="${plan_line}"$'\n'
    DIAG_T2+="${plan_line}"$'\n'
    DIAG_T3+="${plan_line}"$'\n'
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))

    local eff_row_cnt="$row_cnt"
    (( eff_row_cnt >= 1 )) || eff_row_cnt=1

    # Manager / Sub-manager top box geometry: centred over the span of the row_cnt boxes
    local span=$(( eff_row_cnt * box_w + (eff_row_cnt - 1) * gap ))
    local mgr_L=$(( (span - box_w) / 2 ))
    (( mgr_L >= 0 )) || mgr_L=0
    if (( mgr_L + box_w > columns )); then
      mgr_L=$(( columns - box_w ))
    fi
    local M=$(( mgr_L + half_box ))
    local mgr_pad="${SPACES_PAD:0:$mgr_L}"

    local top_box_label="$MANAGER_ID"
    [[ -n "$zoom_target" ]] && top_box_label="$zoom_target"
    trunc_str "$top_box_label" "$content_w"
    center_str "$REPLY" "$inner_w"
    local mgr_cell="$REPLY"

    local mgr_top mgr_mid mgr_bot_static mgr_bot_dot
    if [[ -n "$zoom_target" ]]; then
      if [[ -n "$c_manager" ]]; then
        mgr_top="${mgr_pad}${c_manager}╔${d_full_bars}╗${reset}"
        mgr_mid="${mgr_pad}${c_manager}║${mgr_cell}║${reset}"
        if (( row_cnt > 0 )); then
          mgr_bot_static="${mgr_pad}${c_manager}╚${d_left_bars}┬${d_right_bars}╝${reset}"
          mgr_bot_dot="${mgr_pad}${c_manager}╚${d_left_bars}${c_running_bright}●${c_manager}${d_right_bars}╝${reset}"
        else
          mgr_bot_static="${mgr_pad}${c_manager}╚${d_full_bars}╝${reset}"
          mgr_bot_dot="$mgr_bot_static"
        fi
      else
        mgr_top="${mgr_pad}╔${d_full_bars}╗"
        mgr_mid="${mgr_pad}║${mgr_cell}║"
        if (( row_cnt > 0 )); then
          mgr_bot_static="${mgr_pad}╚${d_left_bars}┬${d_right_bars}╝"
        else
          mgr_bot_static="${mgr_pad}╚${d_full_bars}╝"
        fi
        mgr_bot_dot="$mgr_bot_static"
      fi
    else
      if [[ -n "$c_manager" ]]; then
        mgr_top="${mgr_pad}${c_manager}┌${full_bars}┐${reset}"
        mgr_mid="${mgr_pad}${c_manager}│${mgr_cell}│${reset}"
        mgr_bot_static="${mgr_pad}${c_manager}└${left_bars}┬${right_bars}┘${reset}"
        mgr_bot_dot="${mgr_pad}${c_manager}└${left_bars}${c_running_bright}●${c_manager}${right_bars}┘${reset}"
      else
        mgr_top="${mgr_pad}┌${full_bars}┐"
        mgr_mid="${mgr_pad}│${mgr_cell}│"
        mgr_bot_static="${mgr_pad}└${left_bars}┬${right_bars}┘"
        mgr_bot_dot="$mgr_bot_static"
      fi
    fi

    if (( row_cnt == 0 )); then
      local empty_top="${mgr_top}"$'\n'"${mgr_mid}"$'\n'"${mgr_bot_static}"$'\n'
      DIAG_T0+="$empty_top"
      DIAG_T1+="$empty_top"
      DIAG_T2+="$empty_top"
      DIAG_T3+="$empty_top"
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 3 ))
      rank=$(( rank + 1 ))
      continue
    fi

    # Compute box centres C_b and running flags for the visible row
    local centers=()
    local box_running=()
    local any_running_edge=0
    local b_idx=0
    while (( b_idx < row_cnt )); do
      local w="${pw[$b_idx]}"
      local L_b=$(( b_idx * (box_w + gap) ))
      local C_b=$(( L_b + half_box ))
      centers[$b_idx]="$C_b"
      if ( [[ "${W_STATE[$w]}" == "running" ]] || (( W_KIDS_RUNNING[w] > 0 )) ) && (( W_ASKING[w] == 0 && W_IS_STALE[w] == 0 )); then
        box_running[$b_idx]=1
        any_running_edge=1
      else
        box_running[$b_idx]=0
      fi
      b_idx=$(( b_idx + 1 ))
    done

    # Build bus line variants (static, midpoint dot, junction dot)
    local min_c="${centers[0]}"
    local max_c="${centers[$(( row_cnt - 1 ))]}"
    (( M < min_c )) && min_c="$M"
    (( M > max_c )) && max_c="$M"

    local bus_pad="${SPACES_PAD:0:$min_c}"
    local bus_static="$bus_pad"
    local bus_mid_dot="$bus_pad"
    local bus_junc_dot="$bus_pad"

    local col_i="$min_c"
    while (( col_i <= max_c )); do
      local is_stem=0 is_ctr=0 is_run_junc=0 is_run_mid=0
      (( col_i == M )) && is_stem=1
      b_idx=0
      while (( b_idx < row_cnt )); do
        local cb="${centers[$b_idx]}"
        if (( col_i == cb )); then
          is_ctr=1
          (( box_running[b_idx] == 1 )) && is_run_junc=1
        fi
        if (( box_running[b_idx] == 1 )); then
          local mid_c=$(( (M + cb) / 2 ))
          (( col_i == mid_c )) && is_run_mid=1
        fi
        b_idx=$(( b_idx + 1 ))
      done

      local ch="─"
      if (( min_c == max_c )); then
        ch="┼"
      elif (( col_i == min_c )); then
        if (( is_stem == 1 && is_ctr == 1 )); then
          ch="├"
        elif (( is_stem == 1 )); then
          ch="└"
        else
          ch="┌"
        fi
      elif (( col_i == max_c )); then
        if (( is_stem == 1 && is_ctr == 1 )); then
          ch="┤"
        elif (( is_stem == 1 )); then
          ch="┘"
        else
          ch="┐"
        fi
      else
        if (( is_stem == 1 && is_ctr == 1 )); then
          ch="┼"
        elif (( is_stem == 1 )); then
          ch="┴"
        elif (( is_ctr == 1 )); then
          ch="┬"
        else
          ch="─"
        fi
      fi

      bus_static+="$ch"
      if (( use_anim == 1 && is_run_mid == 1 )); then
        bus_mid_dot+="${c_running_bright}●${reset}"
      else
        bus_mid_dot+="$ch"
      fi
      if (( use_anim == 1 && is_run_junc == 1 )); then
        bus_junc_dot+="${c_running_bright}●${reset}"
      else
        bus_junc_dot+="$ch"
      fi

      col_i=$(( col_i + 1 ))
    done

    # Build edge line (static and step-3 dot at C_b) and worker boxes
    local edge_static="" edge_dot=""
    local cur_col=0
    local top_row="" l1_row="" l2_row="" l3_row="" l4_row="" l5_row="" bot_row=""

    b_idx=0
    while (( b_idx < row_cnt )); do
      local w="${pw[$b_idx]}"
      local C_b="${centers[$b_idx]}"
      local pad_n=$(( C_b - cur_col ))
      local pad_s="${SPACES_PAD:0:$pad_n}"

      local max_lbl=$(( box_w + gap - 3 ))
      local rem_cols=$(( columns - C_b - 2 ))
      (( rem_cols < max_lbl )) && max_lbl="$rem_cols"
      (( max_lbl >= 1 )) || max_lbl=1

      trunc_str "${W_EDGE_TEXT[$w]}" "$max_lbl"
      local lbl_trunc="$REPLY"
      local arrow_ch="${W_EDGE_ARROW[$w]}"

      local edge_clr=""
      if (( W_ASKING[w] == 1 )); then
        edge_clr="@@ASK_CLR@@"
      else
        case "${W_EDGE_TYPE[$w]}" in
          brief)    edge_clr="$c_brief" ;;
          ANSWER)   edge_clr="$c_answer" ;;
          QUESTION) edge_clr="$c_question" ;;
          done)     edge_clr="$c_done" ;;
          failed)   edge_clr="$c_failed" ;;
        esac
      fi
      if (( W_MSG_RECENT[w] == 1 )) && [[ -n "$reverse" ]]; then
        edge_clr="${reverse}${edge_clr}"
      fi

      if [[ -n "$edge_clr" ]]; then
        edge_static+="${pad_s}${edge_clr}${arrow_ch} ${lbl_trunc}${reset}"
      else
        edge_static+="${pad_s}${arrow_ch} ${lbl_trunc}"
      fi

      if (( use_anim == 1 && box_running[b_idx] == 1 )); then
        if [[ -n "$edge_clr" ]]; then
          edge_dot+="${pad_s}${c_running_bright}●${reset}${edge_clr} ${lbl_trunc}${reset}"
        else
          edge_dot+="${pad_s}${c_running_bright}●${reset} ${lbl_trunc}"
        fi
      else
        if [[ -n "$edge_clr" ]]; then
          edge_dot+="${pad_s}${edge_clr}${arrow_ch} ${lbl_trunc}${reset}"
        else
          edge_dot+="${pad_s}${arrow_ch} ${lbl_trunc}"
        fi
      fi

      cur_col=$(( C_b + 2 + ${#lbl_trunc} ))

      # Worker box content
      local sep=""
      (( b_idx > 0 )) && sep="  "

      local is_sm_node=0
      if [[ -z "$zoom_target" ]] && ( [[ "${W_ROLE[$w]}" == "sub-manager" ]] || (( W_KIDS_TOTAL[w] > 0 )) ); then
        is_sm_node=1
      fi

      local state_plain state_disp box_color=""
      if (( is_sm_node == 1 )); then
        local done_k="${W_KIDS_DONE[$w]}"
        local tot_k="${W_KIDS_TOTAL[$w]}"
        local sm_running=0
        if [[ "${W_STATE[$w]}" == "running" ]] || (( W_KIDS_RUNNING[w] > 0 )); then
          sm_running=1
        fi
        if (( W_ASKING[w] == 1 )); then
          state_plain="? ${done_k}/${tot_k} kids"
          state_disp="$state_plain"
          [[ -n "$c_asking" ]] && box_color="@@ASK_CLR@@"
        elif (( sm_running == 1 )); then
          if (( W_KIDS_RUNNING[w] == 0 && W_IS_STALE[w] == 1 )); then
            state_plain="⚠ ${done_k}/${tot_k} kids"
            state_disp="$state_plain"
            box_color="$c_stale"
          else
            state_plain="⠋ ${done_k}/${tot_k} kids"
            state_disp="@@SPIN@@ ${done_k}/${tot_k} kids"
            box_color="$c_running"
          fi
        else
          case "${W_STATE[$w]}" in
            completed)
              if [[ "${W_VERIFY[$w]}" == "fail" || "${W_VERIFY[$w]}" == "timeout" ]]; then
                state_plain="✗ ${done_k}/${tot_k} kids"
                state_disp="$state_plain"
                box_color="$c_failed"
              else
                state_plain="✓ ${done_k}/${tot_k} kids"
                state_disp="$state_plain"
                box_color="$c_completed"
              fi
              ;;
            failed)
              state_plain="✗ ${done_k}/${tot_k} kids"
              state_disp="$state_plain"
              box_color="$c_failed"
              ;;
            stopped)
              state_plain="⏸ ${done_k}/${tot_k} kids"
              state_disp="$state_plain"
              box_color="$c_stopped"
              ;;
            lost)
              state_plain="? ${done_k}/${tot_k} kids"
              state_disp="$state_plain"
              box_color="$c_failed"
              ;;
            *)
              state_plain="${W_STATE[$w]} ${done_k}/${tot_k} kids"
              state_disp="$state_plain"
              box_color=""
              ;;
          esac
        fi
      else
        resolve_worker_state "$w" "" "$content_w"
        state_plain="$ST_PLAIN"
        state_disp="$ST_DISP"
        box_color="$ST_COLOR"
      fi

      local line5_str=""
      if [[ "${W_STATE[$w]}" == "running" ]]; then
        local out_part=""
        if [[ -n "${W_OUT_AGE[$w]}" ]]; then
          fmt_elapsed "${W_OUT_AGE[$w]}"
          out_part="$REPLY"
        fi
        local act_part="${W_ACTIVITY[$w]}"
        if [[ -n "$out_part" && -n "$act_part" ]]; then
          if (( ${#out_part} + 3 + 4 <= content_w )); then
            line5_str="${out_part} · ${act_part}"
          else
            line5_str="${out_part} ${act_part}"
          fi
        elif [[ -n "$act_part" ]]; then
          line5_str="$act_part"
        elif [[ -n "$out_part" ]]; then
          line5_str="out ${out_part}"
        fi
      else
        if [[ -n "${W_SCOPE_VIOLATION[$w]}" ]]; then
          line5_str="scope!"
        fi
        if [[ -n "${W_MERGE_STATE[$w]}" ]]; then
          if [[ -n "$line5_str" ]]; then
            if (( ${#line5_str} + 3 + ${#W_MERGE_STATE[$w]} <= content_w )); then
              line5_str="${line5_str} · ${W_MERGE_STATE[$w]}"
            else
              line5_str="${line5_str} ${W_MERGE_STATE[$w]}"
            fi
          else
            line5_str="${W_MERGE_STATE[$w]}"
          fi
        fi
      fi

      fmt_elapsed "${W_ELAPSED[$w]}"
      local elapsed_text="$REPLY"
      local box_tok="${W_TOK[$w]}"
      (( is_sm_node == 1 )) && box_tok="${W_BRANCH_TOK[$w]}"
      local tok_s=""
      if (( box_tok > 0 )); then
        fmt_human_count "$box_tok"
        tok_s="$REPLY"
      fi
      local base4_wide="$elapsed_text" base4_tight="$elapsed_text"
      if [[ -n "$tok_s" ]]; then
        base4_wide="${elapsed_text}  ${tok_s}"
        base4_tight="${elapsed_text} ${tok_s}"
      fi

      local line4_str="$base4_wide"
      if (( ${#line4_str} > content_w )); then
        line4_str="$base4_tight"
      fi
      if (( W_ROUND[w] >= 2 )); then
        local r_full="r${W_ROUND[$w]} ${W_ROUND_REASON[$w]}"
        if (( ${#base4_wide} + 2 + ${#r_full} <= content_w )); then
          line4_str="${base4_wide}  ${r_full}"
        elif (( ${#base4_tight} + 1 + ${#r_full} <= content_w )); then
          line4_str="${base4_tight} ${r_full}"
        elif [[ -z "$line5_str" ]]; then
          line5_str="$r_full"
        elif (( ${#line5_str} + 3 + ${#r_full} <= content_w )); then
          line5_str="${line5_str} · ${r_full}"
        elif (( ${#line5_str} + 1 + ${#r_full} <= content_w )); then
          line5_str="${line5_str} ${r_full}"
        else
          line4_str="${base4_tight} ${r_full}"
        fi
      fi

      local line1_str="-"
      if (( is_sm_node == 1 )); then
        local sm_idx="${W_SM_INDEX[$w]:-1}"
        if [[ -n "${W_NAME[$w]}" && -n "${W_ENGINE[$w]}" ]]; then
          line1_str="[${sm_idx}] ${W_NAME[$w]} · ${W_ENGINE[$w]}"
        elif [[ -n "${W_NAME[$w]}" ]]; then
          line1_str="[${sm_idx}] ${W_NAME[$w]}"
        elif [[ -n "${W_ENGINE[$w]}" ]]; then
          line1_str="[${sm_idx}] ${W_ENGINE[$w]}"
        fi
      else
        if [[ -n "${W_NAME[$w]}" && -n "${W_ENGINE[$w]}" ]]; then
          line1_str="${W_NAME[$w]} · ${W_ENGINE[$w]}"
        elif [[ -n "${W_NAME[$w]}" ]]; then
          line1_str="${W_NAME[$w]}"
        elif [[ -n "${W_ENGINE[$w]}" ]]; then
          line1_str="${W_ENGINE[$w]}"
        fi
      fi

      fmt_model_tier "${W_MODEL[$w]}" "${W_MODEL_TIER[$w]}" "$content_w"
      local s_model="$REPLY"

      box_cell "$line1_str" "$inner_w" "$content_w"
      local c1="$REPLY"
      box_cell "$s_model" "$inner_w" "$content_w"
      local c2="$REPLY"
      box_cell "$state_plain" "$inner_w" "$content_w"
      local c3="$REPLY"
      if [[ "$state_disp" != "$state_plain" ]]; then
        c3="${c3/⠋/@@SPIN@@}"
      fi
      box_cell "$line4_str" "$inner_w" "$content_w"
      local c4="$REPLY"
      box_cell "$line5_str" "$inner_w" "$content_w"
      local c5="$REPLY"

      if (( is_sm_node == 1 )); then
        if [[ -n "$box_color" ]]; then
          top_row+="${sep}${box_color}╔${d_left_bars}┴${d_right_bars}╗${reset}"
          l1_row+="${sep}${box_color}║${reset}${c1}${box_color}║${reset}"
          l2_row+="${sep}${box_color}║${reset}${c2}${box_color}║${reset}"
          l3_row+="${sep}${box_color}║${c3}│${reset}"
          l3_row="${l3_row%│${reset}}║${reset}"
          l4_row+="${sep}${box_color}║${reset}${c4}${box_color}║${reset}"
          l5_row+="${sep}${box_color}║${reset}${c5}${box_color}║${reset}"
          bot_row+="${sep}${box_color}╚${d_full_bars}╝${reset}"
        else
          top_row+="${sep}╔${d_left_bars}┴${d_right_bars}╗"
          l1_row+="${sep}║${c1}║"
          l2_row+="${sep}║${c2}║"
          l3_row+="${sep}║${c3}║"
          l4_row+="${sep}║${c4}║"
          l5_row+="${sep}║${c5}║"
          bot_row+="${sep}╚${d_full_bars}╝"
        fi
      elif [[ -n "$box_color" ]]; then
        top_row+="${sep}${box_color}┌${left_bars}┴${right_bars}┐${reset}"
        l1_row+="${sep}${box_color}│${reset}${c1}${box_color}│${reset}"
        l2_row+="${sep}${box_color}│${reset}${c2}${box_color}│${reset}"
        l3_row+="${sep}${box_color}│${c3}│${reset}"
        l4_row+="${sep}${box_color}│${reset}${c4}${box_color}│${reset}"
        l5_row+="${sep}${box_color}│${reset}${c5}${box_color}│${reset}"
        bot_row+="${sep}${box_color}└${full_bars}┘${reset}"
      else
        top_row+="${sep}┌${left_bars}┴${right_bars}┐"
        l1_row+="${sep}│${c1}│"
        l2_row+="${sep}│${c2}│"
        l3_row+="${sep}│${c3}│"
        l4_row+="${sep}│${c4}│"
        l5_row+="${sep}│${c5}│"
        bot_row+="${sep}└${full_bars}┘"
      fi

      b_idx=$(( b_idx + 1 ))
    done

    local box_block="${top_row}"$'\n'"${l1_row}"$'\n'"${l2_row}"$'\n'"${l3_row}"$'\n'"${l4_row}"$'\n'"${l5_row}"$'\n'"${bot_row}"$'\n'
    local mgr_top_mid="${mgr_top}"$'\n'"${mgr_mid}"$'\n'

    if (( use_anim == 1 && any_running_edge == 1 )); then
      DIAG_T0+="${mgr_top_mid}${mgr_bot_dot}"$'\n'"${bus_static}"$'\n'"${edge_static}"$'\n'"${box_block}"
      DIAG_T1+="${mgr_top_mid}${mgr_bot_static}"$'\n'"${bus_mid_dot}"$'\n'"${edge_static}"$'\n'"${box_block}"
      DIAG_T2+="${mgr_top_mid}${mgr_bot_static}"$'\n'"${bus_junc_dot}"$'\n'"${edge_static}"$'\n'"${box_block}"
      DIAG_T3+="${mgr_top_mid}${mgr_bot_static}"$'\n'"${bus_static}"$'\n'"${edge_dot}"$'\n'"${box_block}"
    else
      local static_plan="${mgr_top_mid}${mgr_bot_static}"$'\n'"${bus_static}"$'\n'"${edge_static}"$'\n'"${box_block}"
      DIAG_T0+="$static_plan"
      DIAG_T1+="$static_plan"
      DIAG_T2+="$static_plan"
      DIAG_T3+="$static_plan"
    fi
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 12 ))

    if (( rest_cnt > 0 && expand_earlier == 0 )); then
      local r_done=0 r_fail=0 r_idx="$row_cnt"
      while (( r_idx < pw_cnt )); do
        local rw="${pw[$r_idx]}"
        case "${W_STATE[$rw]}" in
          completed)   r_done=$(( r_done + 1 )) ;;
          failed|lost) r_fail=$(( r_fail + 1 )) ;;
        esac
        r_idx=$(( r_idx + 1 ))
      done
      local sum_plain="  +${rest_cnt} earlier · ✓${r_done} ✗${r_fail}"
      trunc_str "$sum_plain" "$columns"
      local sum_line="$REPLY"
      if [[ -n "$dim" ]]; then
        sum_line="${dim}${sum_line}${reset}"
      fi
      DIAG_T0+="${sum_line}"$'\n'
      DIAG_T1+="${sum_line}"$'\n'
      DIAG_T2+="${sum_line}"$'\n'
      DIAG_T3+="${sum_line}"$'\n'
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
    fi

    local extra_rows=() extra_i=0
    if (( expand_earlier == 1 )); then
      extra_i="$row_cnt"
      while (( extra_i < pw_cnt )); do
        local ew="${pw[$extra_i]}"
        resolve_worker_state "$ew" "${W_STATE[$ew]}" 999
        extra_rows[${#extra_rows[@]}]="  ${W_NAME[$ew]} · ${ST_PLAIN}"
        extra_i=$(( extra_i + 1 ))
      done
    fi
    extra_i=0
    while (( extra_i < pw_cnt )); do
      local ew="${pw[$extra_i]}"
      if [[ -n "${W_DEPS[$ew]}" ]]; then
        extra_rows[${#extra_rows[@]}]="  ${W_NAME[$ew]} after ${W_DEPS[$ew]}"
      fi
      extra_i=$(( extra_i + 1 ))
    done
    if [[ -z "$zoom_target" ]]; then
      extra_i=0
      while (( extra_i < ${#PT_ID[@]} )); do
        if (( PT_PLAN[extra_i] == pi )); then
          extra_rows[${#extra_rows[@]}]="  ${PT_ID[$extra_i]} · pending${PT_DEPS[$extra_i]:+ · after ${PT_DEPS[$extra_i]}}"
        fi
        extra_i=$(( extra_i + 1 ))
      done
    fi
    extra_i=0
    while (( extra_i < ${#extra_rows[@]} && DIAG_LINE_COUNT < diag_budget )); do
      trunc_str "${extra_rows[$extra_i]}" "$columns"
      local extra_line="${dim}${REPLY}${reset}"$'\n' extra_height=1
      if [[ "${extra_rows[$extra_i]}" == *" · pending"* ]] && (( DIAG_LINE_COUNT + 3 <= diag_budget )); then
        trunc_str "${extra_rows[$extra_i]#  }" $(( columns - 4 ))
        local pending_text="$REPLY" pending_w=$(( ${#REPLY} + 2 ))
        local pending_border="${DASHES_PAD:0:$pending_w}"
        extra_line="${dim}┌${pending_border}┐"$'\n'"│ ${pending_text} │"$'\n'"└${pending_border}┘${reset}"$'\n'
        extra_height=3
      fi
      DIAG_T0+="$extra_line"
      DIAG_T1+="$extra_line"
      DIAG_T2+="$extra_line"
      DIAG_T3+="$extra_line"
      DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + extra_height ))
      extra_i=$(( extra_i + 1 ))
    done

    rank=$(( rank + 1 ))
  done
}

# Build pipeline diagram lines into DIAG_T0..DIAG_T3 and DIAG_LINE_COUNT
build_pipeline_diagram() {
  local columns="$1" diag_budget="$2"
  DIAG_T0=""
  DIAG_T1=""
  DIAG_T2=""
  DIAG_T3=""
  DIAG_LINE_COUNT=0

  local p_cnt="${#P_ORDER[@]}"
  local num_expanded="$p_cnt"
  (( num_expanded > 2 )) && num_expanded=2
  local collapsed_cnt=$(( p_cnt - num_expanded ))

  local col_w=$(( (columns - 8) / 5 ))
  if (( columns >= 78 && col_w < 14 )); then
    col_w=14
  fi
  (( col_w >= 1 )) || col_w=1

  local hdr_row=""
  local col_idx=0
  local col_name
  for col_name in RUNNING FIX REVIEW DONE FAILED; do
    if (( col_idx < 4 )); then
      local cell_h
      if (( col_w >= 10 )); then
        pad_str "$col_name" $(( col_w - 3 ))
        cell_h="${REPLY}──▶"
      else
        trunc_str "${col_name}──▶" "$col_w"
        pad_str "$REPLY" "$col_w"
        cell_h="$REPLY"
      fi
      hdr_row+="${cell_h}  "
    else
      trunc_str "$col_name" "$col_w"
      pad_str "$REPLY" "$col_w"
      hdr_row+="$REPLY"
    fi
    col_idx=$(( col_idx + 1 ))
  done
  if (( ${#hdr_row} > columns )); then
    hdr_row="${hdr_row:0:$columns}"
  fi
  DIAG_T0+="${hdr_row}"$'\n'
  DIAG_LINE_COUNT=1

  # Sort workers newest first (by finished, else started)
  local all_w=()
  local wi=0
  while (( wi < TOTAL_WORKERS )); do
    if [[ -n "$zoom_target" ]]; then
      if [[ "${W_PARENT[$wi]}" == "$zoom_target" ]]; then
        all_w[${#all_w[@]}]="$wi"
      fi
    else
      all_w[${#all_w[@]}]="$wi"
    fi
    wi=$(( wi + 1 ))
  done
  local all_cnt="${#all_w[@]}"
  local a=1
  while (( a < all_cnt )); do
    local kw="${all_w[$a]}"
    local kw_ts="${W_STARTED[$kw]}"
    if [[ -n "${W_FINISHED[$kw]}" && "${W_FINISHED[$kw]}" =~ ^[0-9]+$ ]] && (( W_FINISHED[kw] > 0 )); then
      kw_ts="${W_FINISHED[$kw]}"
    fi
    local b=$(( a - 1 ))
    while (( b >= 0 )); do
      local cw="${all_w[$b]}"
      local cw_ts="${W_STARTED[$cw]}"
      if [[ -n "${W_FINISHED[$cw]}" && "${W_FINISHED[$cw]}" =~ ^[0-9]+$ ]] && (( W_FINISHED[cw] > 0 )); then
        cw_ts="${W_FINISHED[$cw]}"
      fi
      local swap=0
      if (( kw_ts > cw_ts )); then
        swap=1
      elif (( kw_ts == cw_ts && W_STARTED[kw] > W_STARTED[cw] )); then
        swap=1
      fi
      if (( swap == 1 )); then
        all_w[$(( b + 1 ))]="${all_w[$b]}"
        b=$(( b - 1 ))
      else
        break
      fi
    done
    all_w[$(( b + 1 ))]="$kw"
    a=$(( a + 1 ))
  done

  local col0_l1=() col0_l2=() col0_l2p=()
  local col1_l1=() col1_l2=() col1_l2p=()
  local col2_l1=() col2_l2=() col2_l2p=()
  local col3_l1=() col3_l2=() col3_l2p=()
  local col4_l1=() col4_l2=() col4_l2p=()

  local idx=0
  while (( idx < all_cnt )); do
    local w="${all_w[$idx]}"
    local b_col=4
    if [[ "${W_STATE[$w]}" == "running" ]] || (( W_KIDS_RUNNING[w] > 0 )); then
      if (( W_ROUND[w] >= 2 )); then
        b_col=1
      else
        b_col=0
      fi
    elif [[ "${W_STATE[$w]}" == "completed" ]]; then
      if [[ "${W_MERGE_STATE[$w]}" == "unmerged" ]]; then
        b_col=2
      else
        b_col=3
      fi
    else
      b_col=4
    fi

    local w_disp_id="${W_NAME[$w]}"
    if [[ -n "${W_PARENT[$w]}" ]]; then
      w_disp_id="${W_PARENT[$w]}›${W_NAME[$w]}"
    fi

    local raw_l1
    if (( p_cnt > 1 )); then
      local full_id="${W_PLAN_NAME[$w]}/${w_disp_id}"
      if (( ${#full_id} + 4 <= col_w )) && [[ -n "${W_ENGINE[$w]}" ]]; then
        raw_l1="${full_id} · ${W_ENGINE[$w]}"
      elif (( ${#full_id} <= col_w )); then
        raw_l1="$full_id"
      elif (( col_w > ${#w_disp_id} + 2 )); then
        trunc_str "${W_PLAN_NAME[$w]}" $(( col_w - ${#w_disp_id} - 1 ))
        raw_l1="${REPLY}/${w_disp_id}"
      else
        raw_l1="$w_disp_id"
      fi
    else
      if (( ${#w_disp_id} + 4 <= col_w )) && [[ -n "${W_ENGINE[$w]}" ]]; then
        raw_l1="${w_disp_id} · ${W_ENGINE[$w]}"
      else
        raw_l1="$w_disp_id"
      fi
    fi
    if [[ -n "${W_MODEL_TIER[$w]}" ]] && (( ${#raw_l1} + 3 + ${#W_MODEL_TIER[$w]} <= col_w )); then
      raw_l1="${raw_l1} · ${W_MODEL_TIER[$w]}"
    fi

    resolve_worker_state "$w" "" "$col_w"
    local state_plain="$ST_PLAIN" state_color="$ST_COLOR" is_spin="$ST_IS_SPIN"

    fmt_elapsed "${W_ELAPSED[$w]}"
    local elapsed_s="$REPLY"
    local raw_l2="$state_plain"
    if [[ -n "${W_SCOPE_VIOLATION[$w]}" ]]; then
      raw_l2="${raw_l2} scope!"
    fi
    if [[ -n "${W_MERGE_STATE[$w]}" ]]; then
      raw_l2="${raw_l2} ${W_MERGE_STATE[$w]}"
    fi
    if (( W_ROUND[w] >= 2 )); then
      raw_l2="${raw_l2} r${W_ROUND[$w]}:${W_ROUND_REASON[$w]}"
    fi
    if (( W_TOK[w] > 0 )); then
      fmt_human_count "${W_TOK[$w]}"
      raw_l2="${raw_l2} ${REPLY}"
    fi
    if [[ "${W_STATE[$w]}" == "running" ]]; then
      if [[ -n "${W_OUT_AGE[$w]}" ]]; then
        fmt_elapsed "${W_OUT_AGE[$w]}"
        raw_l2="${raw_l2} ${REPLY}"
      fi
      if [[ -n "${W_ACTIVITY[$w]}" ]]; then
        raw_l2="${raw_l2} ${W_ACTIVITY[$w]}"
      fi
    fi
    raw_l2="${raw_l2}  ${elapsed_s}"

    trunc_str "$raw_l1" "$col_w"
    pad_str "$REPLY" "$col_w"
    local c_l1="$REPLY"

    trunc_str "$raw_l2" "$col_w"
    pad_str "$REPLY" "$col_w"
    local c_l2_plain="$REPLY"
    local c_l2_disp="$c_l2_plain"
    if (( is_spin == 1 )); then
      c_l2_disp="${c_l2_disp/⠋/@@SPIN@@}"
    fi
    if [[ -n "$state_color" ]]; then
      c_l2_disp="${state_color}${c_l2_disp}${reset}"
    fi

    case "$b_col" in
      0)
        local n="${#col0_l1[@]}"
        col0_l1[$n]="$c_l1"; col0_l2[$n]="$c_l2_disp"; col0_l2p[$n]="$c_l2_plain"
        ;;
      1)
        local n="${#col1_l1[@]}"
        col1_l1[$n]="$c_l1"; col1_l2[$n]="$c_l2_disp"; col1_l2p[$n]="$c_l2_plain"
        ;;
      2)
        local n="${#col2_l1[@]}"
        col2_l1[$n]="$c_l1"; col2_l2[$n]="$c_l2_disp"; col2_l2p[$n]="$c_l2_plain"
        ;;
      3)
        local n="${#col3_l1[@]}"
        col3_l1[$n]="$c_l1"; col3_l2[$n]="$c_l2_disp"; col3_l2p[$n]="$c_l2_plain"
        ;;
      4)
        local n="${#col4_l1[@]}"
        col4_l1[$n]="$c_l1"; col4_l2[$n]="$c_l2_disp"; col4_l2p[$n]="$c_l2_plain"
        ;;
    esac

    idx=$(( idx + 1 ))
  done

  local cnts=("${#col0_l1[@]}" "${#col1_l1[@]}" "${#col2_l1[@]}" "${#col3_l1[@]}" "${#col4_l1[@]}")
  local max_total_cards=0
  local ci=0
  while (( ci < 5 )); do
    (( cnts[ci] > max_total_cards )) && max_total_cards="${cnts[$ci]}"
    ci=$(( ci + 1 ))
  done

  # Each card is 2 lines; reserve 1 line for header, collapsed_cnt for collapsed plans, 1 for +N more
  local avail_lines=$(( diag_budget - 1 - collapsed_cnt ))
  local max_cards=$(( avail_lines / 2 ))
  if (( max_total_cards > max_cards )); then
    max_cards=$(( (avail_lines - 1) / 2 ))
  fi
  (( max_cards >= 1 )) || max_cards=1

  local shown_cards="$max_total_cards"
  (( shown_cards > max_cards )) && shown_cards="$max_cards"

  local empty_cell="${SPACES_PAD:0:$col_w}"
  local card_idx=0
  while (( card_idx < shown_cards )); do
    local row1="" row2_disp="" row2_plain=""
    ci=0
    while (( ci < 5 )); do
      local sep=""
      (( ci > 0 )) && sep="  "
      local cell1="$empty_cell" cell2_disp="$empty_cell" cell2_plain="$empty_cell"
      if (( card_idx < cnts[ci] )); then
        case "$ci" in
          0) cell1="${col0_l1[$card_idx]}"; cell2_disp="${col0_l2[$card_idx]}"; cell2_plain="${col0_l2p[$card_idx]}" ;;
          1) cell1="${col1_l1[$card_idx]}"; cell2_disp="${col1_l2[$card_idx]}"; cell2_plain="${col1_l2p[$card_idx]}" ;;
          2) cell1="${col2_l1[$card_idx]}"; cell2_disp="${col2_l2[$card_idx]}"; cell2_plain="${col2_l2p[$card_idx]}" ;;
          3) cell1="${col3_l1[$card_idx]}"; cell2_disp="${col3_l2[$card_idx]}"; cell2_plain="${col3_l2p[$card_idx]}" ;;
          4) cell1="${col4_l1[$card_idx]}"; cell2_disp="${col4_l2[$card_idx]}"; cell2_plain="${col4_l2p[$card_idx]}" ;;
        esac
      fi
      row1+="${sep}${cell1}"
      row2_disp+="${sep}${cell2_disp}"
      row2_plain+="${sep}${cell2_plain}"
      ci=$(( ci + 1 ))
    done
    if (( ${#row1} > columns )); then
      row1="${row1:0:$columns}"
    fi
    if (( ${#row2_plain} > columns )); then
      row2_disp="${row2_plain:0:$columns}"
    fi
    DIAG_T0+="${row1}"$'\n'"${row2_disp}"$'\n'
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 2 ))
    card_idx=$(( card_idx + 1 ))
  done

  if (( max_total_cards > shown_cards )); then
    local more_disp="" more_plain=""
    ci=0
    while (( ci < 5 )); do
      local sep=""
      (( ci > 0 )) && sep="  "
      local extra=$(( cnts[ci] - shown_cards ))
      if (( extra > 0 )); then
        trunc_str "+${extra} more" "$col_w"
        pad_str "$REPLY" "$col_w"
        local mcell="$REPLY"
        more_plain+="${sep}${mcell}"
        if [[ -n "$dim" ]]; then
          more_disp+="${sep}${dim}${mcell}${reset}"
        else
          more_disp+="${sep}${mcell}"
        fi
      else
        more_plain+="${sep}${empty_cell}"
        more_disp+="${sep}${empty_cell}"
      fi
      ci=$(( ci + 1 ))
    done
    if (( ${#more_plain} > columns )); then
      more_disp="${more_plain:0:$columns}"
    fi
    DIAG_T0+="${more_disp}"$'\n'
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
  fi

  local rank="$num_expanded"
  while (( rank < p_cnt )); do
    local pi="${P_ORDER[$rank]}"
    format_collapsed_plan_line "$pi" "$columns"
    DIAG_T0+="${REPLY}"$'\n'
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
    rank=$(( rank + 1 ))
  done

  # Pipeline columns stay compact; plan details share the remaining diagram space.
  local detail_i=0
  while (( detail_i < num_expanded && DIAG_LINE_COUNT < diag_budget )); do
    local detail_pi="${P_ORDER[$detail_i]}"
    format_plan_header_line "$detail_pi" "$columns"
    DIAG_T0+="${REPLY}"$'\n'
    DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
    local detail_w=0
    while (( detail_w < TOTAL_WORKERS && DIAG_LINE_COUNT < diag_budget )); do
      if [[ "${W_PLAN_NAME[$detail_w]}" == "${P_NAME[$detail_pi]}" && -n "${W_DEPS[$detail_w]}" ]] &&
         { [[ -z "$zoom_target" || "${W_PARENT[$detail_w]}" == "$zoom_target" ]]; }; then
        trunc_str "  ${W_NAME[$detail_w]} after ${W_DEPS[$detail_w]}" "$columns"
        DIAG_T0+="${REPLY}"$'\n'
        DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
      fi
      detail_w=$(( detail_w + 1 ))
    done
    local detail_pt=0
    while [[ -z "$zoom_target" ]] && (( detail_pt < ${#PT_ID[@]} && DIAG_LINE_COUNT < diag_budget )); do
      if (( PT_PLAN[detail_pt] == detail_pi )); then
        trunc_str "  ${PT_ID[$detail_pt]} · pending${PT_DEPS[$detail_pt]:+ · after ${PT_DEPS[$detail_pt]}}" "$columns"
        DIAG_T0+="${dim}${REPLY}${reset}"$'\n'
        DIAG_LINE_COUNT=$(( DIAG_LINE_COUNT + 1 ))
      fi
      detail_pt=$(( detail_pt + 1 ))
    done
    detail_i=$(( detail_i + 1 ))
  done

  DIAG_T1="$DIAG_T0"
  DIAG_T2="$DIAG_T0"
  DIAG_T3="$DIAG_T0"
}

# ---------------------------------------------------------------------------
# Lifecycle flow chart (graph layout): numbered stage nodes, labelled edges,
# "Waiting on you" group, outcomes, conversation notes, history line, footer.
# ---------------------------------------------------------------------------
LC_NODE_W=18
LC_EDGE_W=9
LC_LANE_PLAN=""
LC_SHOWN_PLANS=""
LANE_BLOCK=""
LANE_LINES=0

fmt_elapsed_short() {
  local s="${1:-0}"
  (( s >= 0 )) || s=0
  if (( s < 60 )); then
    REPLY="${s}s"
  elif (( s < 3600 )); then
    REPLY="$(( s / 60 ))m"
  else
    printf -v REPLY '%dh%02dm' $(( s / 3600 )) $(( s % 3600 / 60 ))
  fi
}

# Remove UUID-looking tokens and collapse whitespace.
lc_clean_text() {
  local s="$1" uuid_re='[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
  while [[ "$s" =~ $uuid_re ]]; do
    s="${s/${BASH_REMATCH[0]}/}"
  done
  s="${s//$'\t'/ }"
  while [[ "$s" == *"  "* ]]; do
    s="${s//  / }"
  done
  s="${s# }"
  REPLY="${s% }"
}

# First sentence of a message body (keeps a trailing ? or !).
lc_first_sentence() {
  lc_clean_text "${1%%$'\n'*}"
  local s="$REPLY" head sep
  head="${s%%[.?!] *}"
  if [[ "$head" != "$s" ]]; then
    sep="${s:${#head}:1}"
    [[ "$sep" != "." ]] || sep=""
    s="${head}${sep}"
  fi
  REPLY="$s"
}

# Title of a brief: first line after "## Goal", else first non-empty line without leading #.
lc_brief_title() {
  local h_idx="$1" all line stripped text="" want=0 title="" first_head="" first_plain=""
  local goal_re='^[[:space:]]*#+[[:space:]]*[Gg]oal[[:space:]]*:?[[:space:]]+([^[:space:]].*)$'
  all="${H_BODY[$h_idx]}"$'\n'"${H_TAIL[$h_idx]:-}"
  while IFS= read -r line; do
    stripped="${line#"${line%%[![:space:]]*}"}"
    [[ -n "$stripped" ]] || continue
    if [[ "$stripped" == "#"* ]]; then
      if [[ "$line" =~ $goal_re ]]; then
        title="${BASH_REMATCH[1]}"
        break
      fi
      text="${stripped#"${stripped%%[![:space:]#]*}"}"
      case "$text" in
        [Gg]oal|[Gg]oal:) want=1; continue ;;
        ""|Selection*|"Files you own"*|"Shared plan"*|Plan|Rules|Verification*) continue ;;
      esac
      [[ -n "$first_head" ]] || first_head="$text"
      continue
    fi
    if [[ "$stripped" =~ ^[Gg]oal:[[:space:]]+([^[:space:]].*)$ ]]; then
      title="${BASH_REMATCH[1]}"
      break
    fi
    case "$stripped" in
      [Gg]oal|[Gg]oal:) want=1; continue ;;
      Selection:*|"Files you own"*) continue ;;
    esac
    if (( want == 1 )); then
      lc_first_sentence "$stripped"
      title="$REPLY"
      break
    fi
    [[ -n "$first_plain" ]] || first_plain="$stripped"
  done <<< "$all"
  [[ -n "$title" ]] || title="${first_head:-$first_plain}"
  while [[ "$title" == "#"* ]]; do
    title="${title###}"
    title="${title#"${title%%[![:space:]]*}"}"
  done
  local goal_pfx_re='^[Gg]oal:?[[:space:]]*(.*)$'
  if [[ "$title" =~ $goal_pfx_re ]]; then
    title="${BASH_REMATCH[1]}"
  fi
  lc_first_sentence "$title"
  title="$REPLY"
  lc_clean_text "$title"
}

# Set LC_BOX0..LC_BOX4 (each LC_NODE_W columns wide).
# args: line1 line2 line3 border_colour line1_colour line3_colour
lc_box() {
  local bars="${DASHES_PAD:0:16}" bc="$4" c1="$5" c3="$6" cell
  LC_BOX0="${bc}╭${bars}╮${reset}"
  LC_BOX4="${bc}╰${bars}╯${reset}"
  box_cell "$1" 16 14
  LC_BOX1="${bc}│${reset}${c1}${REPLY}${reset}${bc}│${reset}"
  box_cell "$2" 16 14
  LC_BOX2="${bc}│${reset}${dim}${REPLY}${reset}${bc}│${reset}"
  box_cell "$3" 16 14
  cell="$REPLY"
  if [[ "$3" == "●"* ]] && (( use_anim == 1 )) && [[ "$6" == "$c_running" ]]; then
    cell="${cell/●/@@SPIN@@}"
  fi
  LC_BOX3="${bc}│${reset}${c3}${cell}${reset}${bc}│${reset}"
}

# Set LC_EDGE (LC_EDGE_W columns) for a verb label.
lc_edge() {
  local label="$1" col=""
  local fill=$(( LC_EDGE_W - 2 - ${#label} ))
  (( fill >= 1 )) || fill=1
  case "$label" in
    brief|fix) col="$c_brief" ;;
    ask)       col="$c_question" ;;
    answer)    col="$c_answer" ;;
    done)      col="$c_done" ;;
    failed)    col="$c_failed" ;;
  esac
  LC_EDGE="${col}─${label}${DASHES_PAD:0:$fill}▶${reset}"
}

# Chip text and colour for worker index $1 -> LC_CHIP, LC_CHIP_COL.
lc_chip() {
  local wi="$1" ask_col="$c_asking"
  (( use_color == 0 )) || ask_col="@@ASK_CLR@@"
  case "${W_STATE[$wi]}" in
    running)
      if (( W_ASKING[wi] == 1 )); then
        LC_CHIP="? waiting"; LC_CHIP_COL="$ask_col"
      else
        fmt_elapsed_short "${W_ELAPSED[$wi]}"
        LC_CHIP="● running ${REPLY}"; LC_CHIP_COL="$c_running"
      fi
      ;;
    completed) LC_CHIP="✓ done";    LC_CHIP_COL="$c_completed" ;;
    failed)    LC_CHIP="✗ failed";  LC_CHIP_COL="$c_failed" ;;
    lost)      LC_CHIP="✗ lost";    LC_CHIP_COL="$c_failed" ;;
    stopped)   LC_CHIP="⏸ stopped"; LC_CHIP_COL="$c_stopped" ;;
    *)         LC_CHIP="${W_STATE[$wi]:-?}"; LC_CHIP_COL="$c_stopped" ;;
  esac
}

lc_edge_label() {
  local wi="$1"
  case "${W_EDGE_TYPE[$wi]}" in
    ANSWER)   REPLY="answer" ;;
    QUESTION) REPLY="ask" ;;
    done)
      # A running worker whose last message is "done" has been re-briefed (a fix round).
      if [[ "${W_STATE[$wi]}" == "running" ]]; then REPLY="fix"; else REPLY="done"; fi
      ;;
    failed)   REPLY="failed" ;;
    *)
      if (( W_ROUND[wi] > 1 )); then REPLY="fix"; else REPLY="brief"; fi
      ;;
  esac
}

# Append the lane of manager $1 to LANE_BLOCK / LANE_LINES.
# args: manager row_budget columns show_label
lc_render_lane() {
  local mgr="$1" row_budget="$2" columns="$3" show_label="$4"
  # Fan-out: manager on the left, worker nodes in 1..3 columns on the right. Each column hangs on
  # its own trunk (2 cols of prefix + LC_EDGE_W of edge + LC_NODE_W of node); columns after the
  # first are fed by a rail above the first row. Workers run in parallel: no edge joins two nodes.
  local colw=$(( LC_NODE_W + LC_EDGE_W + 2 )) ne=1
  if (( columns >= 110 )); then
    ne=$(( (columns - LC_NODE_W) / colw ))
    (( ne <= 3 )) || ne=3
    (( columns >= 150 || ne <= 2 )) || ne=2
  fi

  # The manager's most relevant plan (P_ORDER is ranked) that has top-level workers.
  local plan="" pi wi
  for pi in ${P_ORDER[@]+"${P_ORDER[@]}"}; do
    for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
      if [[ "${W_MGR[$wi]}" == "$mgr" && -z "${W_PARENT[$wi]}" && "${W_PLAN_NAME[$wi]}" == "${P_NAME[$pi]}" ]]; then
        plan="${P_NAME[$pi]}"
        break 2
      fi
    done
  done
  [[ -n "$plan" ]] || return 0
  LC_SHOWN_PLANS+="|${plan}|"
  [[ -n "$LC_LANE_PLAN" ]] || LC_LANE_PLAN="$plan"

  # Top-level workers of that plan in start order (stable insertion sort).
  local lane=() n=0 k j key
  for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
    if [[ "${W_MGR[$wi]}" == "$mgr" && -z "${W_PARENT[$wi]}" && "${W_PLAN_NAME[$wi]}" == "$plan" ]]; then
      lane[$n]="$wi"
      n=$(( n + 1 ))
    fi
  done
  for (( k = 1; k < n; k++ )); do
    key="${lane[$k]}"
    j=$(( k - 1 ))
    while (( j >= 0 )) && (( W_STARTED[${lane[$j]}] > W_STARTED[$key] )); do
      lane[$(( j + 1 ))]="${lane[$j]}"
      j=$(( j - 1 ))
    done
    lane[$(( j + 1 ))]="$key"
  done

  (( ne <= n )) || ne=n
  local rows=$(( (n + ne - 1) / ne )) first_row=0 skipped=0
  (( row_budget >= 1 )) || row_budget=1
  if (( rows > row_budget )); then
    first_row=$(( rows - row_budget ))
    skipped=$(( first_row * ne ))
  fi

  if [[ "$show_label" == 1 ]]; then
    trunc_str "▸ ${mgr} · plan ${plan}" "$columns"
    LANE_BLOCK+="${bold}${REPLY}${reset}"$'\n'
    LANE_LINES=$(( LANE_LINES + 1 ))
  fi
  if (( skipped > 0 )); then
    LANE_BLOCK+="${dim}… ${skipped} earlier${reset}"$'\n'
    LANE_LINES=$(( LANE_LINES + 1 ))
  fi

  local blank="${SPACES_PAD:0:$LC_EDGE_W}" gap="${SPACES_PAD:0:$LC_NODE_W}"
  local cblank="${SPACES_PAD:0:$(( LC_EDGE_W + LC_NODE_W ))}"
  local row c pos rail
  for (( row = first_row; row < rows; row++ )); do
    local L0 L1 L2 L3 L4 kl=() kc=() maxk=0 kk
    if (( row == first_row )); then
      local m_engine="manager"
      if [[ "$mgr" == "$MANAGER_ID" && -n "${SQUAD_DEVKIT_MANAGER_CLIENT:-}" ]]; then
        m_engine="$SQUAD_DEVKIT_MANAGER_CLIENT"
      fi
      lc_box "$mgr" "$m_engine" "◆ manager" "$c_manager" "$c_manager" "$c_manager"
      L0="$LC_BOX0"; L1="$LC_BOX1"; L2="$LC_BOX2"; L3="$LC_BOX3"; L4="$LC_BOX4"
      if (( ne > 1 )); then
        # Rail above the first row: feeds the trunk of every column.
        rail="${gap} ┌"
        for (( c = 1; c < ne; c++ )); do
          rail+="${DASHES_PAD:0:$(( LC_EDGE_W + LC_NODE_W + 1 ))}"
          if (( c == ne - 1 )); then rail+="┐"; else rail+="┬"; fi
        done
        LANE_BLOCK+="${dim}${rail}${reset}"$'\n'
        LANE_LINES=$(( LANE_LINES + 1 ))
      fi
    else
      L0="$gap"; L1="$gap"; L2="$gap"; L3="$gap"; L4="$gap"
    fi
    for (( c = 0; c < ne; c++ )); do
      pos=$(( row * ne + c ))
      kc[$c]=0
      if (( pos >= n )); then
        L0+="  ${cblank}"; L1+="  ${cblank}"; L2+="  ${cblank}"; L3+="  ${cblank}"; L4+="  ${cblank}"
        continue
      fi
      local later=0 top=" " conn=" " glyph hang=" "
      (( pos + ne >= n )) || later=1
      if (( row > first_row || ne > 1 )); then top="│"; fi
      if (( later == 1 )); then hang="│"; fi
      if (( row == first_row && c == 0 )); then
        conn="─"
        if (( ne > 1 )); then
          if (( later == 1 )); then glyph="┼"; else glyph="┤"; fi
        elif (( later == 1 )); then glyph="┬"; else glyph="─"; fi
      elif (( later == 1 )); then glyph="├"; else glyph="└"; fi
      wi="${lane[$pos]}"
      lc_chip "$wi"
      local chip="$LC_CHIP" chip_col="$LC_CHIP_COL" key
      printf -v key '%02d %s' $(( pos + 1 )) "${W_NAME[$wi]}"
      local role="${W_ROLE[$wi]:-dev}" l2 mw
      [[ "$role" != "sub-manager" ]] || role="sub-mgr"
      mw=$(( 14 - ${#role} - 3 ))
      if (( mw >= 4 )); then
        fmt_short_model "${W_MODEL[$wi]}" "$mw"
        l2="${role} · ${REPLY}"
      else
        fmt_short_model "${W_MODEL[$wi]}" 14
        l2="$REPLY"
      fi
      lc_box "$key" "$l2" "$chip" "$chip_col" "$bold" "$chip_col"
      lc_edge_label "$wi"
      lc_edge "$REPLY"
      L0+="${dim} ${top}${reset}${blank}${LC_BOX0}"
      L1+="${dim} ${top}${reset}${blank}${LC_BOX1}"
      L2+="${dim}${conn}${glyph}${reset}${LC_EDGE}${LC_BOX2}"
      L3+="${dim} ${hang}${reset}${blank}${LC_BOX3}"
      L4+="${dim} ${hang}${reset}${blank}${LC_BOX4}"

      # Sub-manager children: indented mini-row under the node (its own children only).
      local kid_shown=0 kid_total=0 ki avail txt pad glyph_k
      avail="$LC_NODE_W"
      if (( ne == 1 )); then avail=$(( columns - LC_NODE_W - LC_EDGE_W - 2 )); fi
      (( avail >= 8 )) || avail=8
      for (( ki = 0; ki < TOTAL_WORKERS; ki++ )); do
        [[ "${W_PARENT[$ki]}" == "${W_NAME[$wi]}" ]] || continue
        kid_total=$(( kid_total + 1 ))
        (( kid_shown < 3 )) || continue
        kid_shown=$(( kid_shown + 1 ))
        lc_chip "$ki"
        glyph_k="${LC_CHIP%% *}"
        printf -v txt '└ %02d %s · %s' "$kid_shown" "${W_NAME[$ki]}" "$glyph_k"
        trunc_str "$txt" "$avail"
        if [[ "$REPLY" == "$txt" ]]; then
          pad=$(( ne == 1 ? 0 : avail - ${#txt} ))
          kl[$(( c * 5 + kc[c] ))]="${txt%"$glyph_k"}${LC_CHIP_COL}${glyph_k}${reset}${SPACES_PAD:0:$pad}"
        else
          pad=$(( ne == 1 ? 0 : avail - ${#REPLY} ))
          kl[$(( c * 5 + kc[c] ))]="${REPLY}${SPACES_PAD:0:$pad}"
        fi
        kc[$c]=$(( kc[c] + 1 ))
      done
      if (( kid_total > kid_shown )); then
        printf -v txt '└ +%d more' $(( kid_total - kid_shown ))
        kl[$(( c * 5 + kc[c] ))]="${dim}${txt}${reset}${SPACES_PAD:0:$(( ne == 1 ? 0 : avail - ${#txt} ))}"
        kc[$c]=$(( kc[c] + 1 ))
      fi
      if (( kc[c] > maxk )); then maxk="${kc[$c]}"; fi
    done
    LANE_BLOCK+="${L0}"$'\n'"${L1}"$'\n'"${L2}"$'\n'"${L3}"$'\n'"${L4}"$'\n'
    LANE_LINES=$(( LANE_LINES + 5 ))
    for (( kk = 0; kk < maxk; kk++ )); do
      local kline="$gap" ktrunk
      for (( c = 0; c < ne; c++ )); do
        pos=$(( row * ne + c ))
        ktrunk=" "
        if (( pos + ne < n )); then ktrunk="│"; fi
        kline+="${dim} ${ktrunk}${reset}${SPACES_PAD:0:$LC_EDGE_W}"
        if (( kk < kc[c] )); then kline+="${kl[$(( c * 5 + kk ))]}"; else kline+="${gap}"; fi
      done
      LANE_BLOCK+="${kline}"$'\n'
      LANE_LINES=$(( LANE_LINES + 1 ))
    done
  done
  return 0
}

# Outcomes line for all shown workers -> LC_OUT_PLAIN / LC_OUT_DISP ("" when none).
lc_outcomes() {
  local columns="$1" ok=() bad=() wi
  for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
    # Only the plans on screen (all plans before the lanes are rendered).
    if [[ -n "$LC_SHOWN_PLANS" && "$LC_SHOWN_PLANS" != *"|${W_PLAN_NAME[$wi]}|"* ]]; then
      continue
    fi
    case "${W_STATE[$wi]}" in
      completed)   ok[${#ok[@]}]="${W_NAME[$wi]}" ;;
      failed|lost) bad[${#bad[@]}]="${W_NAME[$wi]}" ;;
    esac
  done
  LC_OUT_PLAIN=""; LC_OUT_DISP=""
  (( ${#ok[@]} + ${#bad[@]} > 0 )) || return 0
  local so="${#ok[@]}" sb="${#bad[@]}" plain="" disp="" okp badp i
  while :; do
    okp=""; badp=""
    if (( ${#ok[@]} > 0 )); then
      okp="✓"
      for (( i = 0; i < so; i++ )); do okp+=" ${ok[$i]}"; done
      (( so >= ${#ok[@]} )) || okp+=" +$(( ${#ok[@]} - so ))"
    fi
    if (( ${#bad[@]} > 0 )); then
      badp="✗"
      for (( i = 0; i < sb; i++ )); do badp+=" ${bad[$i]}"; done
      (( sb >= ${#bad[@]} )) || badp+=" +$(( ${#bad[@]} - sb ))"
    fi
    plain="Outcomes  ${okp}"
    disp="${bold}Outcomes${reset}  ${c_completed}${okp}${reset}"
    if [[ -n "$badp" ]]; then
      plain+="${okp:+   }${badp}"
      disp+="${okp:+   }${c_failed}${badp}${reset}"
    fi
    if (( ${#plain} <= columns )) || (( so == 0 && sb == 0 )); then
      break
    fi
    if (( so >= sb && so > 0 )); then so=$(( so - 1 )); else sb=$(( sb - 1 )); fi
  done
  if (( ${#plain} > columns )); then
    trunc_str "$plain" "$columns"
    plain="$REPLY"; disp="$REPLY"
  fi
  LC_OUT_PLAIN="$plain"
  LC_OUT_DISP="$disp"
  return 0
}

# Succeeds when history message $1 is part of worker $2's own exchange with its manager
# (a sub-manager's chat with its children belongs to the children's lines).
lc_msg_for_worker() {
  local i="$1" w="$2" other ki
  if [[ "${H_FROM[$i]}" == "$w" ]]; then
    other="${H_TO[$i]}"
  elif [[ "${H_TO[$i]}" == "$w" ]]; then
    other="${H_FROM[$i]}"
  else
    return 1
  fi
  for (( ki = 0; ki < TOTAL_WORKERS; ki++ )); do
    if [[ "${W_NAME[$ki]}" == "$other" && "${W_PARENT[$ki]}" == "$w" ]]; then
      return 1
    fi
  done
  return 0
}

# Conversation notes: one line per worker, newest first -> LC_CONV_LINES.
lc_conversation() {
  local columns="$1" max_lines="$2"
  LC_CONV_LINES=()
  (( max_lines > 0 )) || return 0
  local hc="${#H_TS[@]}" i wi seen="|" names=() last_i=() wn
  for (( i = hc - 1; i >= 0; i-- )); do
    for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
      wn="${W_NAME[$wi]}"
      if [[ "$seen" != *"|${wn}|"* ]] && lc_msg_for_worker "$i" "$wn"; then
        seen+="${wn}|"
        names[${#names[@]}]="$wn"
        last_i[${#last_i[@]}]="$i"
      fi
    done
    (( ${#names[@]} < max_lines )) || break
  done
  local nw=0 nn k
  for nn in ${names[@]+"${names[@]}"}; do
    (( ${#nn} <= nw )) || nw="${#nn}"
  done
  (( nw <= 14 )) || nw=14
  for (( k = 0; k < ${#names[@]} && k < max_lines; k++ )); do
    # One bounded line per worker: brief "<title>" · fix×N · last <verb> HH:MM [· ? asked "…"]
    local w="${names[$k]}" title="task" briefs=0 verb="" pending="" hhmm tail_txt line_txt
    for (( i = 0; i < hc; i++ )); do
      lc_msg_for_worker "$i" "$w" || continue
      case "${H_TYPE[$i]}" in
        brief)
          briefs=$(( briefs + 1 ))
          if (( briefs == 1 )); then
            lc_brief_title "$i"
            title="${REPLY:-task}"
          fi
          verb="brief"; pending=""
          ;;
        QUESTION)
          clean_msg_preview QUESTION "${H_BODY[$i]}"
          lc_first_sentence "$REPLY"
          pending="$REPLY"; verb="ask"
          ;;
        ANSWER)  verb="answer"; pending="" ;;
        done)    verb="done"; pending="" ;;
        failed)  verb="failed"; pending="" ;;
      esac
    done
    if (( briefs > 1 )) && [[ "$verb" == "brief" ]]; then verb="fix"; fi
    rfc3339_to_hhmm "${H_TS[${last_i[$k]}]}"
    hhmm="$REPLY"
    tail_txt=""
    (( briefs <= 1 )) || tail_txt=" · fix×$(( briefs - 1 ))"
    tail_txt+=" · last ${verb:-brief} ${hhmm}"
    if [[ -n "$pending" ]]; then
      trunc_str "$pending" 28
      tail_txt+=" · ? asked \"${REPLY}\""
    fi
    pad_str "$w" "$nw"
    local head_txt="$REPLY" tmax
    tmax=$(( columns - ${#head_txt} - 10 - ${#tail_txt} ))
    (( tmax >= 8 )) || tmax=8
    trunc_str "$title" "$tmax"
    line_txt="${head_txt}  brief \"${REPLY}\"${tail_txt}"
    trunc_str "$line_txt" "$columns"
    LC_CONV_LINES[$k]="$REPLY"
  done
  return 0
}

# Waiting group: workers whose last message is an unanswered QUESTION.
lc_waiting() {
  local columns="$1" max_lines="$2"
  LC_WAIT_BLOCK=""; LC_WAIT_LINES=0
  local waiting=() wi
  for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
    if [[ "${W_STATE[$wi]}" == "running" ]] && (( W_ASKING[wi] == 1 )); then
      waiting[${#waiting[@]}]="$wi"
    fi
  done
  local nwait="${#waiting[@]}"
  (( nwait > 0 )) || return 0
  local ask_col="$c_asking"
  (( use_color == 0 )) || ask_col="@@ASK_CLR@@"
  LC_WAIT_BLOCK="${bold}Waiting on you (${nwait})${reset}"$'\n'
  LC_WAIT_LINES=1
  local shown=0 i q age head tail avail
  for wi in "${waiting[@]}"; do
    if (( shown >= max_lines )); then
      LC_WAIT_BLOCK+="${dim}+$(( nwait - shown )) more${reset}"$'\n'
      LC_WAIT_LINES=$(( LC_WAIT_LINES + 1 ))
      break
    fi
    q=""; age=""
    for (( i = ${#H_TS[@]} - 1; i >= 0; i-- )); do
      if [[ "${H_FROM[$i]}" == "${W_NAME[$wi]}" && "${H_TYPE[$i]}" == "QUESTION" ]]; then
        clean_msg_preview QUESTION "${H_BODY[$i]}"
        lc_clean_text "$REPLY"
        q="$REPLY"
        rfc3339_to_epoch "${H_TS[$i]}"
        if (( REPLY > 0 )); then
          fmt_elapsed_short $(( DATA_NOW - REPLY ))
          age="$REPLY"
        fi
        break
      fi
    done
    head="? ${W_NAME[$wi]}  "
    tail=""
    [[ -z "$age" ]] || tail="  · ${age}"
    avail=$(( columns - ${#head} - ${#tail} ))
    (( avail >= 1 )) || avail=1
    trunc_str "$q" "$avail"
    LC_WAIT_BLOCK+="${ask_col}${head}${REPLY}${tail}${reset}"$'\n'
    LC_WAIT_LINES=$(( LC_WAIT_LINES + 1 ))
    shown=$(( shown + 1 ))
  done
  return 0
}

build_lifecycle_frame() {
  local columns="$1" lines="$2" rule_line="$3"
  ensure_pad_len "$columns"
  local failed_total=$(( FAILED_COUNT + LOST_COUNT ))

  LANE_BLOCK=""; LANE_LINES=0; LC_SHOWN_PLANS=""; LC_LANE_PLAN=""
  local is_live=0
  (( once == 1 )) || is_live=1

  lc_waiting "$columns" 3
  local wait_block="$LC_WAIT_BLOCK" wait_lines="$LC_WAIT_LINES"

  lc_outcomes "$columns"
  local out_plain="$LC_OUT_PLAIN" out_disp="$LC_OUT_DISP" out_lines=0
  if [[ -n "$out_plain" ]] && (( focus == 0 )); then
    out_lines=1
  fi

  local flow_cfg="${SQUAD_ORCHESTRATION_FLOW_LINES:-6}"
  [[ "$flow_cfg" =~ ^[0-9]+$ ]] || flow_cfg=6
  local hist_cnt="${#H_TS[@]}"

  local mgrs=("${MANAGERS_LIST[@]}")
  (( ${#mgrs[@]} > 0 )) || mgrs=("$MANAGER_ID")
  local nm="${#mgrs[@]}" show_label=0
  (( all_managers == 0 )) || show_label=1

  local hist_line_cnt=1 footer_lines=0 conv_min=0
  (( focus == 0 )) || hist_line_cnt=0
  (( is_live == 0 )) || footer_lines=1
  if (( focus == 0 && hist_cnt > 0 && flow_cfg > 0 )); then
    conv_min=3
  fi

  # Rows of nodes that fit; one line per manager is kept for its label / "earlier" note.
  local avail=$(( lines - 1 - wait_lines - out_lines - hist_line_cnt - footer_lines - conv_min - nm ))
  local row_budget=$(( avail / 5 / nm ))
  (( row_budget >= 1 )) || row_budget=1

  local mi
  if (( TOTAL_WORKERS > 0 )); then
    for (( mi = 0; mi < nm; mi++ )); do
      lc_render_lane "${mgrs[$mi]}" "$row_budget" "$columns" "$show_label"
    done
  fi
  lc_outcomes "$columns"
  out_plain="$LC_OUT_PLAIN"
  out_disp="$LC_OUT_DISP"
  if [[ -z "$out_plain" ]] || (( focus == 1 )); then
    out_lines=0
  else
    out_lines=1
  fi

  # -- header (1 line): drop time/tokens, shorten the plan, drop the plan, then truncate
  local mgr_txt="$MANAGER_ID" client="${SQUAD_DEVKIT_MANAGER_CLIENT:-}"
  (( all_managers == 0 )) || mgr_txt="all managers (${nm})"
  local first_start=0 wi span="" tokp=""
  for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
    if (( first_start == 0 || W_STARTED[wi] < first_start )); then
      first_start="${W_STARTED[$wi]}"
    fi
  done
  if (( first_start > 0 )); then
    fmt_elapsed_short $(( DATA_NOW - first_start ))
    span="$REPLY"
  fi
  if (( TOTAL_TOKENS > 0 )); then
    fmt_human_count "$TOTAL_TOKENS"
    tokp="${REPLY} tok"
  fi
  local sep="  ·  " who="● ${mgr_txt}"
  if [[ -n "$client" ]] && (( all_managers == 0 )); then
    who+=" · ${client}"
  fi
  local counts="●${RUNNING_COUNT} running ✓${COMPLETED_COUNT} ✗${failed_total}"
  local time_tok="${span}${tokp:+  ${tokp}}"
  local plan_seg="" hdr_plain="" hdr_disp="" stage
  for stage in 0 1 2 3; do
    plan_seg=""
    if [[ -n "$LC_LANE_PLAN" ]] && (( all_managers == 0 )) && (( stage < 3 )); then
      plan_seg="plan ${LC_LANE_PLAN}"
      if (( stage == 2 )); then
        trunc_str "$plan_seg" 24
        plan_seg="$REPLY"
      fi
    fi
    hdr_plain="${who}"
    [[ -z "$plan_seg" ]] || hdr_plain+="${sep}${plan_seg}"
    hdr_plain+="${sep}${counts}"
    if (( stage == 0 )) && [[ -n "$time_tok" ]]; then
      hdr_plain+="${sep}${time_tok}"
    fi
    if (( ${#hdr_plain} <= columns )); then
      break
    fi
  done
  if (( ${#hdr_plain} > columns )); then
    trunc_str "$hdr_plain" "$columns"
    hdr_disp="$REPLY"
  else
    hdr_disp="${c_manager}${who}${reset}"
    [[ -z "$plan_seg" ]] || hdr_disp+="${sep}${bold}${plan_seg}${reset}"
    hdr_disp+="${sep}${c_running}●${RUNNING_COUNT} running${reset} ${c_completed}✓${COMPLETED_COUNT}${reset} ${c_failed}✗${failed_total}${reset}"
    if (( stage == 0 )) && [[ -n "$time_tok" ]]; then
      hdr_disp+="${sep}${dim}${time_tok}${reset}"
    fi
  fi

  local frame="${hdr_disp}"$'\n' used=1
  if (( TOTAL_WORKERS == 0 )); then
    trunc_str "No worker runs in this session yet." "$columns"
    frame+="${REPLY}"$'\n'
    used=$(( used + 1 ))
  else
    frame+="${LANE_BLOCK}"
    used=$(( used + LANE_LINES ))
  fi
  frame+="${wait_block}"
  used=$(( used + wait_lines ))

  if (( focus == 0 && TOTAL_WORKERS > 0 )); then
    if (( out_lines > 0 )); then
      frame+="${out_disp}"$'\n'
      used=$(( used + 1 ))
    fi

    # Older plans: one summary line, expanded into a list with key h.
    local older=0 old_done=0 old_fail=0 pi older_idx=()
    for (( pi = 0; pi < ${#P_NAME[@]}; pi++ )); do
      if [[ "$LC_SHOWN_PLANS" != *"|${P_NAME[$pi]}|"* ]]; then
        older=$(( older + 1 ))
        old_done=$(( old_done + P_DONE_CNT[pi] ))
        old_fail=$(( old_fail + P_FAIL_CNT[pi] ))
        older_idx[${#older_idx[@]}]="$pi"
      fi
    done
    local hist_block="" hist_used=0
    if (( older > 0 )); then
      local noun="plans" hl
      (( older != 1 )) || noun="plan"
      hl="History  ${older} earlier ${noun} · ✓${old_done} ✗${old_fail}"
      (( is_live == 0 )) || hl+="  (h to expand)"
      trunc_str "$hl" "$columns"
      hist_block="${dim}${REPLY}${reset}"$'\n'
      hist_used=1
      if (( history_expanded == 1 && is_live == 1 )); then
        local room=$(( lines - used - footer_lines - 3 )) shown_old=0 oi
        for oi in "${older_idx[@]}"; do
          (( shown_old < room )) || break
          format_collapsed_plan_line "$oi" "$columns"
          hist_block+="${REPLY}"$'\n'
          hist_used=$(( hist_used + 1 ))
          shown_old=$(( shown_old + 1 ))
        done
      fi
    fi

    # Conversation notes fill what is left (rule + title + lines).
    local conv_room=$(( lines - used - hist_used - footer_lines - 2 )) conv_n="$flow_cfg" cl
    (( conv_n <= conv_room )) || conv_n="$conv_room"
    if (( hist_cnt > 0 && conv_n > 0 )); then
      lc_conversation "$columns" "$conv_n"
      if (( ${#LC_CONV_LINES[@]} > 0 )); then
        frame+="${rule_line}"$'\n'"${bold}Conversation${reset}"$'\n'
        for cl in "${LC_CONV_LINES[@]}"; do
          frame+="${cl}"$'\n'
        done
      fi
    fi
    frame+="${hist_block}"
  fi

  if (( is_live == 1 )); then
    local keys=""
    if (( AUTO_CLOSE_PINNED == 1 )); then
      keys="pinned · q quit"
    elif (( AUTO_CLOSE_COUNTING == 1 )); then
      if (( columns >= 80 )); then
        if (( TOTAL_WORKERS == 0 )); then
          keys="Nothing running · closing in ${AUTO_CLOSE_REMAINING}s · p keep open · Enter close now"
        else
          keys="All done · closing in ${AUTO_CLOSE_REMAINING}s · p keep open · Enter close now"
        fi
      else
        keys="closing in ${AUTO_CLOSE_REMAINING}s · p keep · ⏎ close"
      fi
    else
      keys="l layout  c cards  a all  h history  f focus  q quit"
      (( focus == 0 )) || keys="l layout  a all managers  f unfocus  q quit"
    fi
    trunc_str "$keys" "$columns"
    frame+="${dim}${REPLY}${reset}"$'\n'
  fi

  FRAME_TPL[0]="$frame"
  FRAME_TPL[1]="$frame"
  FRAME_TPL[2]="$frame"
  FRAME_TPL[3]="$frame"
  return 0
}

# Short model for the list view:
# Strip a leading vendor prefix (gemini-, claude-, gpt-, opencode-go/)
# and then a leading version token matching ^[0-9]+(\.[0-9]+)*-
list_short_model() {
  local m="${1:-}"
  m="${m//[[:space:]]/}"
  [[ -n "$m" ]] || { REPLY="default"; return 0; }
  if [[ "$m" == opencode-go/* ]]; then
    m="${m#opencode-go/}"
  else
    m="${m##*/}"
  fi
  if [[ "$m" == gemini-* ]]; then
    m="${m#gemini-}"
  elif [[ "$m" == claude-* ]]; then
    m="${m#claude-}"
  elif [[ "$m" == gpt-* ]]; then
    m="${m#gpt-}"
  fi
  local ver_re='^[0-9]+(\.[0-9]+)*-(.*)$'
  if [[ "$m" =~ $ver_re ]]; then
    m="${BASH_REMATCH[2]}"
  fi
  [[ -n "$m" ]] || m="default"
  REPLY="$m"
}

# Format brief title for list view:
# Drop backticks, cut at the first ", " / " so " / " — " / ": " after the first 20 chars,
# then at most 48 chars on a word boundary with "…".
fmt_list_brief_title() {
  local t="$1"
  t="${t//[\`]/}"
  while [[ "$t" == "#"* ]]; do
    t="${t###}"
    t="${t#"${t%%[![:space:]]*}"}"
  done
  local goal_pfx_re='^[Gg]oal:?[[:space:]]*(.*)$'
  if [[ "$t" =~ $goal_pfx_re ]]; then
    t="${BASH_REMATCH[1]}"
  fi
  lc_clean_text "$t"
  t="$REPLY"
  t="${t//[\`]/}"

  # Cut at the first ", " / " so " / " — " / ": " after the first 20 chars
  if (( ${#t} > 20 )); then
    local cut_idx=-1
    local rest="${t:20}"
    local idx
    local delims=(", " " so " " — " ": ")
    for d in "${delims[@]}"; do
      if [[ "$rest" == *"$d"* ]]; then
        local before="${rest%%"$d"*}"
        idx=$(( 20 + ${#before} ))
        if (( cut_idx < 0 || idx < cut_idx )); then
          cut_idx=$idx
        fi
      fi
    done
    if (( cut_idx >= 20 )); then
      t="${t:0:$cut_idx}"
      t="${t%"${t##*[![:space:]]}"}"
    fi
  fi

  while [[ "$t" == *[,\:—\ -] ]]; do
    t="${t%[,\:—\ -]}"
  done

  # Then at most 48 chars on a word boundary with "…"
  if (( ${#t} > 48 )); then
    local sub="${t:0:47}"
    if [[ "${t:47:1}" =~ [[:space:]] ]]; then
      sub="${sub%"${sub##*[![:space:]]}"}"
    elif [[ "$sub" == *" "* ]]; then
      sub="${sub% *}"
      sub="${sub%"${sub##*[![:space:]]}"}"
    fi
    while [[ "$sub" == *[,\:—\ -] ]]; do
      sub="${sub%[,\:—\ -]}"
    done
    t="${sub}…"
  fi

  lc_clean_text "$t"
  t="$REPLY"
  [[ -n "$t" ]] || t="task"
  REPLY="$t"
}

# Outcome failure text reader: reads from worker messages, status file, or log tail,
# maps credits/resource errors to "AI credits too low", and strips UUIDs and paths.
worker_failure_text() {
  local w="$1"
  local wn="${W_NAME[$w]}"
  local raw_msg="" i
  for (( i = ${#H_TS[@]} - 1; i >= 0; i-- )); do
    if [[ "${H_FROM[$i]}" == "$wn" || "${H_TO[$i]}" == "$wn" || "${H_BODY[$i]}" == *"$wn "* || "${H_BODY[$i]}" == *"$wn("* ]]; then
      if [[ "${H_TYPE[$i]}" == "failed" || "${H_BODY[$i]}" == *" failed"* || "${H_BODY[$i]}" == *"error"* || "${H_BODY[$i]}" == *"exit status"* || "${H_BODY[$i]}" == *"credits"* ]]; then
        raw_msg="${H_BODY[$i]}"
        break
      fi
    fi
  done

  # Parse Log path from the message
  local log_file=""
  if [[ "$raw_msg" =~ Log:[[:space:]]*([^[:space:]]+) ]]; then
    log_file="${BASH_REMATCH[1]}"
    log_file="${log_file%.}"
    log_file="${log_file%,}"
  fi

  # Or status file's log= for that attempt
  local prev_round=$(( W_ROUND[w] - 1 ))
  local sf_list=()
  (( prev_round >= 1 )) && sf_list+=("$workers_dir/${wn}-${prev_round}.status")
  sf_list+=("$workers_dir/${wn}.status")

  if [[ -z "$log_file" || ! -f "$log_file" ]]; then
    for sf in "${sf_list[@]}" "$workers_dir/${wn}"*.status; do
      [[ -f "$sf" ]] || continue
      local sline
      while IFS= read -r sline || [[ -n "$sline" ]]; do
        if [[ "$sline" == log=* && -z "$log_file" ]]; then
          log_file="${sline#log=}"
          [[ -f "$log_file" ]] && break 2
        fi
      done < "$sf"
    done
  fi

  if [[ -z "$log_file" || ! -f "$log_file" ]]; then
    if [[ -n "${W_LOG[$w]:-}" && -f "${W_LOG[$w]}" ]]; then
      log_file="${W_LOG[$w]}"
    else
      for lf in "$workers_dir/${wn}"*.log; do
        if [[ -f "$lf" ]]; then
          log_file="$lf"
          break
        fi
      done
    fi
  fi

  # Parse exit status N
  local exit_n=""
  if [[ "$raw_msg" =~ exit[[:space:]]+status[[:space:]]+([0-9]+) ]]; then
    exit_n="${BASH_REMATCH[1]}"
  fi
  if [[ -z "$exit_n" ]]; then
    for sf in "${sf_list[@]}" "$workers_dir/${wn}"*.status; do
      [[ -f "$sf" ]] || continue
      while IFS= read -r sline || [[ -n "$sline" ]]; do
        if [[ "$sline" =~ ^(exit|code)=([0-9]+) ]]; then
          exit_n="${BASH_REMATCH[2]}"
          break 2
        fi
      done < "$sf"
    done
  fi

  local found_reason=""
  if [[ -n "$log_file" && -f "$log_file" ]]; then
    local tail_content
    tail_content="$(tail -n 200 "$log_file" 2>/dev/null || true)"
    if [[ -n "$tail_content" ]]; then
      # In order:
      # 1. "AI credits balance is too low" or RESOURCE_EXHAUSTED or "429" -> "AI credits too low"
      if [[ "$tail_content" == *"AI credits balance is too low"* ]] || \
         [[ "$tail_content" =~ [Aa][Ii][[:space:]]+credits[[:space:]]+balance[[:space:]]+is[[:space:]]+too[[:space:]]+low ]] || \
         [[ "$tail_content" == *"RESOURCE_EXHAUSTED"* ]] || \
         [[ "$tail_content" == *"429"* ]] || \
         [[ "$tail_content" =~ [Cc]redits[[:space:]]+balance[[:space:]]+is[[:space:]]+too[[:space:]]+low ]]; then
        found_reason="AI credits too low"
      # 2. "rate limit" or "usage limit" -> "rate limited"
      elif [[ "$tail_content" =~ [Rr]ate[[:space:]]+limit ]] || \
           [[ "$tail_content" =~ [Uu]sage[[:space:]]+limit ]]; then
        found_reason="rate limited"
      # 3. "timed out" or "timeout" -> "timed out"
      elif [[ "$tail_content" =~ [Tt]imed[[:space:]]+out ]] || \
           [[ "$tail_content" =~ [Tt]imeout ]]; then
        found_reason="timed out"
      # 4. Otherwise the first line starting with "error:" or "Error:" (prefix removed, max 40 chars)
      else
        local l
        while IFS= read -r l || [[ -n "$l" ]]; do
          if [[ "$l" =~ ^[[:space:]]*[Ee]rror:[[:space:]]*(.*)$ ]]; then
            local clean_err="${BASH_REMATCH[1]}"
            clean_err="$(printf '%s' "$clean_err" | sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}//g; s#(/[a-zA-Z0-9_.-]+)+##g; s#~/[a-zA-Z0-9_.-]+##g; s/Reassign.*//g; s/Log:.*//g')"
            lc_clean_text "$clean_err"
            clean_err="$REPLY"
            if [[ -n "$clean_err" ]]; then
              trunc_str "$clean_err" 40
              found_reason="$REPLY"
              break
            fi
          fi
        done <<< "$tail_content"
      fi
    fi
  fi

  # Fallback if log file doesn't exist or had no match:
  if [[ -z "$found_reason" ]]; then
    local check_text="$raw_msg"
    for sf in "${sf_list[@]}" "$workers_dir/${wn}"*.status; do
      [[ -f "$sf" ]] || continue
      while IFS= read -r sline || [[ -n "$sline" ]]; do
        if [[ "$sline" == error=* || "$sline" == failed=* || "$sline" == reason=* ]]; then
          check_text="${check_text} ${sline#*=}"
        fi
      done < "$sf"
    done
    if [[ "$check_text" =~ [Aa][Ii][[:space:]]+credits[[:space:]]+balance[[:space:]]+is[[:space:]]+too[[:space:]]+low ]] || \
       [[ "$check_text" =~ RESOURCE_EXHAUSTED ]] || \
       [[ "$check_text" =~ 429 ]] || \
       [[ "$check_text" =~ [Cc]redits[[:space:]]+balance[[:space:]]+is[[:space:]]+too[[:space:]]+low ]]; then
      found_reason="AI credits too low"
    elif [[ "$check_text" =~ [Rr]ate[[:space:]]+limit ]] || \
         [[ "$check_text" =~ [Uu]sage[[:space:]]+limit ]]; then
      found_reason="rate limited"
    elif [[ "$check_text" =~ [Tt]imed[[:space:]]+out ]] || \
         [[ "$check_text" =~ [Tt]imeout ]]; then
      found_reason="timed out"
    fi
  fi

  # Fallback: exit status N
  if [[ -z "$found_reason" ]]; then
    if [[ -n "$exit_n" ]]; then
      found_reason="exit status $exit_n"
    else
      found_reason="error"
    fi
  fi

  # Never show UUIDs, paths, "Reassign" or "Log:" text.
  found_reason="$(printf '%s' "$found_reason" | sed -E 's/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}//g; s#(/[a-zA-Z0-9_.-]+)+##g; s#~/[a-zA-Z0-9_.-]+##g; s/Reassign.*//g; s/Log:.*//g')"
  lc_clean_text "$found_reason"
  found_reason="$REPLY"
  [[ -n "$found_reason" ]] || found_reason="error"
  REPLY="$found_reason"
}

render_list_worker_rows() {
  local w="$1"
  local columns="$2"
  local mod_col_w="${3:-12}"
  local wn="${W_NAME[$w]}"

  # Row 1:
  local glyph_char="●" glyph_disp="●"
  case "${W_STATE[$w]}" in
    running)
      if (( W_ASKING[w] == 1 )); then
        glyph_char="?"
        if (( use_color == 1 )); then
          glyph_disp="${c_asking}?${reset}"
        else
          glyph_disp="?"
        fi
      else
        glyph_char="●"
        if (( use_color == 1 )); then
          glyph_disp="${c_running}●${reset}"
        else
          glyph_disp="●"
        fi
      fi
      ;;
    completed)
      if [[ "${W_VERIFY[$w]}" == "fail" || "${W_VERIFY[$w]}" == "timeout" ]]; then
        glyph_char="✗"
        if (( use_color == 1 )); then
          glyph_disp="${c_failed}✗${reset}"
        else
          glyph_disp="✗"
        fi
      else
        glyph_char="✓"
        if (( use_color == 1 )); then
          glyph_disp="${c_completed}✓${reset}"
        else
          glyph_disp="✓"
        fi
      fi
      ;;
    failed|lost)
      glyph_char="✗"
      if (( use_color == 1 )); then
        glyph_disp="${c_failed}✗${reset}"
      else
        glyph_disp="✗"
      fi
      ;;
    stopped)
      glyph_char="■"
      if (( use_color == 1 )); then
        glyph_disp="${c_stopped}■${reset}"
      else
        glyph_disp="■"
      fi
      ;;
    *)
      glyph_char="●"
      glyph_disp="●"
      ;;
  esac

  local id_col_w=8
  if (( ${#wn} + 1 > id_col_w )); then
    id_col_w=$(( ${#wn} + 1 ))
  fi
  pad_str "$wn" "$id_col_w"
  local id_padded="$REPLY"

  local eng_mod_padded=""
  if (( columns >= 48 )); then
    local eng="${W_ENGINE[$w]}"
    list_short_model "${W_MODEL[$w]}"
    local mod_short="$REPLY"
    trunc_str "$mod_short" 16
    mod_short="$REPLY"
    pad_str "$mod_short" "$mod_col_w"
    local mod_padded="$REPLY"
    eng_mod_padded="${eng} · ${mod_padded}    "
  fi

  fmt_elapsed "${W_ELAPSED[$w]}"
  local elapsed="$REPLY"
  pad_str "$elapsed" 8
  local elapsed_padded="$REPLY"

  local act=""
  if (( W_ROUND[w] > 1 )); then
    act="attempt ${W_ROUND[w]}"
  elif [[ -n "${W_ACTIVITY[$w]}" ]]; then
    act="${W_ACTIVITY[$w]}"
  else
    case "${W_STATE[$w]}" in
      running)
        if (( W_ASKING[w] == 1 )); then
          act="waiting"
        else
          act="running"
        fi
        ;;
      completed) act="done" ;;
      failed|lost) act="failed" ;;
      stopped) act="stopped" ;;
      *) act="${W_STATE[$w]}" ;;
    esac
  fi

  local prefix_plain="  ${glyph_char} ${id_padded}${eng_mod_padded}${elapsed_padded}"
  local prefix_disp="  ${glyph_disp} ${id_padded}${eng_mod_padded}${elapsed_padded}"
  local avail1=$(( columns - ${#prefix_plain} ))
  local act_disp=""
  if (( avail1 > 0 )); then
    trunc_str "$act" "$avail1"
    act_disp="$REPLY"
  fi

  clamp_line "${prefix_disp}${act_disp}" "$columns"
  LIST_NORMAL_ROW[$w]="$REPLY"
  local r1_full="${prefix_plain}${act_disp}"
  pad_str "$r1_full" "$columns"
  clamp_line "${reverse}${REPLY}${reset}" "$columns"
  LIST_SELECTED_ROW[$w]="$REPLY"
  LIST_ROW1="@@LIST_ROW_$w@@"

  # Row 2:
  local row2_indent="            ↳ "
  if (( columns < 36 )); then
    row2_indent="    ↳ "
  fi
  local avail2=$(( columns - ${#row2_indent} ))
  (( avail2 >= 1 )) || avail2=1

  # 1. Brief title
  local brief_title="task"
  local hc="${#H_TS[@]}" hi
  for (( hi = 0; hi < hc; hi++ )); do
    if lc_msg_for_worker "$hi" "$wn" && [[ "${H_TYPE[$hi]}" == "brief" ]]; then
      lc_brief_title "$hi"
      brief_title="$REPLY"
      break
    fi
  done
  if [[ "$brief_title" == "task" || -z "$brief_title" || "$brief_title" == "##"* || "$brief_title" =~ ^[Gg]oal ]]; then
    if [[ -n "${W_TITLE[$w]:-}" ]]; then
      brief_title="${W_TITLE[$w]}"
    fi
  fi
  fmt_list_brief_title "$brief_title"
  brief_title="$REPLY"

  # 2. Questions
  local q_part=""
  if (( W_ASKING[w] == 1 )); then
    local q_text=""
    for (( hi = hc - 1; hi >= 0; hi-- )); do
      if [[ "${H_FROM[$hi]}" == "$wn" && "${H_TYPE[$hi]}" == "QUESTION" ]]; then
        clean_msg_preview QUESTION "${H_BODY[$hi]}"
        lc_first_sentence "$REPLY"
        lc_clean_text "$REPLY"
        q_text="$REPLY"
        break
      fi
    done
    if [[ -n "$q_text" ]]; then
      local c_yellow=$'\033[33m'
      if (( use_color == 1 )); then
        q_part="${c_yellow}asks: ${q_text}${reset}${dim}"
      else
        q_part="asks: ${q_text}"
      fi
    fi
  else
    local q_ans=0
    for (( hi = 0; hi < hc; hi++ )); do
      if [[ "${H_FROM[$hi]}" == "$wn" && "${H_TYPE[$hi]}" == "QUESTION" ]]; then
        local ai
        for (( ai = hi + 1; ai < hc; ai++ )); do
          if [[ "${H_TO[$ai]}" == "$wn" && "${H_TYPE[$ai]}" == "ANSWER" ]]; then
            q_ans=$(( q_ans + 1 ))
            break
          fi
        done
      fi
    done
    if (( q_ans == 1 )); then
      q_part="1 question answered"
    elif (( q_ans > 1 )); then
      q_part="${q_ans} questions answered"
    fi
  fi

  # 3. Fix rounds
  local fix_part=""
  if [[ "${W_ROUND_REASON[$w]:-}" == "fix" ]] || [[ -z "${W_ROUND_REASON[$w]:-}" && "${W_PREV_STATE[$w]:-}" != "failed" ]]; then
    local brief_cnt=0
    for (( hi = 0; hi < hc; hi++ )); do
      if lc_msg_for_worker "$hi" "$wn" && [[ "${H_TYPE[$hi]}" == "brief" ]]; then
        brief_cnt=$(( brief_cnt + 1 ))
      fi
    done
    if (( brief_cnt > 1 )); then
      fix_part="fix ×$(( brief_cnt - 1 ))"
    fi
  fi

  # 4. Outcome
  local outcome_part=""
  if [[ -n "${W_MERGED[$w]}" || "${W_MERGE_STATE[$w]}" == "merged" ]]; then
    outcome_part="merged"
  elif [[ "${W_STATE[$w]}" == "failed" || "${W_STATE[$w]}" == "lost" ]]; then
    worker_failure_text "$w"
    outcome_part="failed: $REPLY"
  elif (( W_ROUND[w] > 1 )) && [[ "${W_PREV_STATE[$w]:-}" == "failed" || "${W_ROUND_REASON[$w]:-}" == "failed" ]]; then
    worker_failure_text "$w"
    outcome_part="attempt $(( W_ROUND[w] - 1 )) failed: $REPLY"
  elif [[ "${W_STATE[$w]}" == "completed" ]]; then
    outcome_part="report ready"
  fi

  # Truncate ONLY the title so that every part stays whole
  local parts="" parts_plain=""
  if [[ -n "$q_part" ]]; then
    local q_plain="${q_part//[$'\033'][^m]*m/}"
    parts="${parts} · ${q_part}"
    parts_plain="${parts_plain} · ${q_plain}"
  fi
  if [[ -n "$fix_part" ]]; then
    parts="${parts} · ${fix_part}"
    parts_plain="${parts_plain} · ${fix_part}"
  fi
  if [[ -n "$outcome_part" ]]; then
    parts="${parts} · ${outcome_part}"
    parts_plain="${parts_plain} · ${outcome_part}"
  fi

  display_width "$parts_plain"
  local avail_title=$(( avail2 - DW ))
  display_width "$brief_title"
  if (( avail_title <= 0 )); then
    brief_title=""
  elif (( DW > avail_title )); then
    if (( avail_title <= 1 )); then
      brief_title="…"
    else
      cut_cols "$brief_title" $(( avail_title - 1 ))
      local sub="$REPLY"
      if [[ "${brief_title:${#sub}:1}" =~ [[:space:]] ]]; then
        sub="${sub%"${sub##*[![:space:]]}"}"
      elif [[ "$sub" == *" "* ]]; then
        sub="${sub% *}"
        sub="${sub%"${sub##*[![:space:]]}"}"
      fi
      while [[ "$sub" == *[,\:—\ -] ]]; do
        sub="${sub%[,\:—\ -]}"
      done
      brief_title="${sub}…"
    fi
  fi

  local summary=""
  if [[ -z "$brief_title" ]]; then
    summary="${parts# · }"
  else
    summary="${brief_title}${parts}"
  fi

  if [[ -n "$dim" ]]; then
    LIST_ROW2="${dim}${row2_indent}${summary}${reset}"
  else
    LIST_ROW2="${row2_indent}${summary}"
  fi
}

build_history_screen() {
  local columns="$1" rule_line="$2"
  terminal_lines
  local screen_lines="$REPLY"
  local h_frame=""
  local hdr="squad · message history (${#H_TS[@]} messages)"
  trunc_str "$hdr" "$columns"
  if (( use_color == 1 )); then
    h_frame+="${bold}${REPLY}${reset}"$'\n'
  else
    h_frame+="${REPLY}"$'\n'
  fi
  h_frame+="${rule_line}"$'\n'
  local max_msgs=$(( screen_lines - 4 ))
  (( max_msgs >= 1 )) || max_msgs=1
  local hist_cnt="${#H_TS[@]}"
  if (( hist_cnt == 0 )); then
    h_frame+="  No messages in history."$'\n'
  else
    local start_i=$(( hist_cnt - max_msgs ))
    (( start_i >= 0 )) || start_i=0
    local hi
    for (( hi = start_i; hi < hist_cnt; hi++ )); do
      local f_type="${H_TYPE[$hi]}"
      rfc3339_to_hhmm "${H_TS[$hi]}"
      local prefix="  ${REPLY}  ${H_FROM[$hi]} ──${f_type}──▶ ${H_TO[$hi]}  "
      clean_msg_preview "$f_type" "${H_BODY[$hi]}"
      local preview="$REPLY"
      local avail=$(( columns - ${#prefix} ))
      (( avail >= 1 )) || avail=1
      trunc_str "$preview" "$avail"
      h_frame+="${prefix}${REPLY}"$'\n'
    done
  fi
  h_frame+="${rule_line}"$'\n'
  local ftr="Esc or h returns"
  trunc_str "$ftr" "$columns"
  if [[ -n "$dim" ]]; then
    h_frame+="${dim}${REPLY}${reset}"$'\n'
  else
    h_frame+="${REPLY}"$'\n'
  fi
  FRAME_TPL[0]="$h_frame"
  FRAME_TPL[1]="$h_frame"
  FRAME_TPL[2]="$h_frame"
  FRAME_TPL[3]="$h_frame"
}

build_list_frame() {
  local columns="$1" lines="$2" rule_line="$3"
  ensure_pad_len "$columns"

  LIST_WORKER_ORDER=()

  local mgrs=("${MANAGERS_LIST[@]}")
  (( ${#mgrs[@]} > 0 )) || mgrs=("$MANAGER_ID")
  local nm="${#mgrs[@]}"
  (( all_managers == 1 )) || nm=1

  local frame=""
  local mi
  for (( mi = 0; mi < nm; mi++ )); do
    local mgr="${mgrs[$mi]}"

    local m_workers=() wi
    for (( wi = 0; wi < TOTAL_WORKERS; wi++ )); do
      if (( all_managers == 0 )) || [[ "${W_MGR[$wi]}" == "$mgr" ]]; then
        m_workers[${#m_workers[@]}]="$wi"
      fi
    done

    # Size model column to the longest short model shown (max 16)
    local list_model_col_w=0
    for wi in ${m_workers[@]+"${m_workers[@]}"}; do
      list_short_model "${W_MODEL[$wi]}"
      local m_len=${#REPLY}
      (( m_len <= 16 )) || m_len=16
      if (( m_len > list_model_col_w )); then
        list_model_col_w=$m_len
      fi
    done
    (( list_model_col_w <= 16 )) || list_model_col_w=16
    (( list_model_col_w >= 1 )) || list_model_col_w=12

    local m_run=0 m_done=0 m_fail=0
    for wi in ${m_workers[@]+"${m_workers[@]}"}; do
      case "${W_STATE[$wi]}" in
        running)   m_run=$(( m_run + 1 )) ;;
        completed) m_done=$(( m_done + 1 )) ;;
        failed|lost) m_fail=$(( m_fail + 1 )) ;;
      esac
    done

    local left="squad · ${mgr} · ${WS_NAME}"
    local right_plain="" right_disp=""
    if (( m_run > 0 )); then
      local r_seg="● ${m_run} running"
      right_plain="$r_seg"
      if (( use_color == 1 )); then
        right_disp="${c_running}${r_seg}${reset}"
      else
        right_disp="$r_seg"
      fi
    fi
    if (( m_done > 0 )); then
      local d_seg="✓ ${m_done} done"
      if [[ -n "$right_plain" ]]; then
        right_plain="${right_plain}   ${d_seg}"
        if (( use_color == 1 )); then
          right_disp="${right_disp}   ${c_completed}${d_seg}${reset}"
        else
          right_disp="${right_disp}   ${d_seg}"
        fi
      else
        right_plain="$d_seg"
        if (( use_color == 1 )); then
          right_disp="${c_completed}${d_seg}${reset}"
        else
          right_disp="$d_seg"
        fi
      fi
    fi
    if (( m_fail > 0 )); then
      local f_seg="✗ ${m_fail} failed"
      if [[ -n "$right_plain" ]]; then
        right_plain="${right_plain}   ${f_seg}"
        if (( use_color == 1 )); then
          right_disp="${right_disp}   ${c_failed}${f_seg}${reset}"
        else
          right_disp="${right_disp}   ${f_seg}"
        fi
      else
        right_plain="$f_seg"
        if (( use_color == 1 )); then
          right_disp="${c_failed}${f_seg}${reset}"
        else
          right_disp="$f_seg"
        fi
      fi
    fi

    local hdr_gap=$(( columns - ${#left} - ${#right_plain} ))
    if (( hdr_gap < 1 )); then
      left="squad · ${mgr}"
      hdr_gap=$(( columns - ${#left} - ${#right_plain} ))
    fi
    if (( hdr_gap < 1 )); then
      trunc_str "${left} ${right_plain}" "$columns"
      frame+="${REPLY}"$'\n'
    else
      frame+="${left}${SPACES_PAD:0:$hdr_gap}${right_disp}"$'\n'
    fi
    frame+="${rule_line}"$'\n'

    if (( ${#m_workers[@]} == 0 )); then
      trunc_str "No worker runs in this session yet." "$columns"
      frame+="${REPLY}"$'\n'
      continue
    fi

    local rendered_plans=0
    local p_rank
    for (( p_rank = 0; p_rank < ${#P_ORDER[@]}; p_rank++ )); do
      local pi="${P_ORDER[$p_rank]}"
      local pname="${P_NAME[$pi]}"

      local pw=()
      for wi in "${m_workers[@]}"; do
        if [[ "${W_PLAN_NAME[$wi]}" == "$pname" ]]; then
          pw[${#pw[@]}]="$wi"
        fi
      done
      (( ${#pw[@]} > 0 )) || continue

      local p_run=0 p_ask=0 p_done=0 p_fail=0 p_merged_cnt=0
      for wi in "${pw[@]}"; do
        if [[ "${W_STATE[$wi]}" == "running" ]]; then
          p_run=$(( p_run + 1 ))
          (( W_ASKING[wi] == 1 )) && p_ask=$(( p_ask + 1 ))
        elif [[ "${W_STATE[$wi]}" == "completed" ]]; then
          p_done=$(( p_done + 1 ))
          if [[ -n "${W_MERGED[$wi]}" || "${W_MERGE_STATE[$wi]}" == "merged" ]]; then
            p_merged_cnt=$(( p_merged_cnt + 1 ))
          fi
        elif [[ "${W_STATE[$wi]}" == "failed" || "${W_STATE[$wi]}" == "lost" ]]; then
          p_fail=$(( p_fail + 1 ))
        fi
      done

      local p_all_merged=0
      if (( p_done > 0 && p_merged_cnt == p_done && p_run == 0 && p_fail == 0 )); then
        p_all_merged=1
      fi

      if (( rendered_plans > 0 )); then
        frame+=""$'\n'
      fi
      rendered_plans=$(( rendered_plans + 1 ))

      if (( p_run == 0 && p_ask == 0 && expand_earlier == 0 )); then
        local p_title="$pname"
        local pr_plain="" pr_disp=""
        if (( p_done > 0 )); then
          pr_plain="✓ ${p_done} done"
          if (( use_color == 1 )); then
            pr_disp="${c_completed}✓ ${p_done} done${reset}"
          else
            pr_disp="$pr_plain"
          fi
        fi
        if (( p_fail > 0 )); then
          local pf_seg="✗ ${p_fail} failed"
          if [[ -n "$pr_plain" ]]; then
            pr_plain="${pr_plain}   ${pf_seg}"
            if (( use_color == 1 )); then
              pr_disp="${pr_disp}   ${c_failed}${pf_seg}${reset}"
            else
              pr_disp="${pr_disp}   ${pf_seg}"
            fi
          else
            pr_plain="$pf_seg"
            if (( use_color == 1 )); then
              pr_disp="${c_failed}${pf_seg}${reset}"
            else
              pr_disp="$pf_seg"
            fi
          fi
        fi
        if (( p_all_merged == 1 )); then
          pr_plain="${pr_plain:+${pr_plain} }· merged"
          pr_disp="${pr_disp:+${pr_disp} }· merged"
        fi

        local p_gap=$(( columns - ${#p_title} - ${#pr_plain} ))
        if (( p_gap < 1 )); then
          trunc_str "${p_title} ${pr_plain}" "$columns"
          frame+="${REPLY}"$'\n'
        else
          frame+="${p_title}${SPACES_PAD:0:$p_gap}${pr_disp}"$'\n'
        fi
      else
        local p_title_disp="$pname"
        if (( use_color == 1 )); then
          p_title_disp="${bold}${pname}${reset}"
        fi
        trunc_str "$pname" "$columns"
        frame+="${p_title_disp}"$'\n'

        local sorted_pw=()
        for wi in "${pw[@]}"; do
          if [[ "${W_STATE[$wi]}" == "running" ]] && (( W_ASKING[wi] == 1 )); then
            sorted_pw[${#sorted_pw[@]}]="$wi"
          fi
        done
        for wi in "${pw[@]}"; do
          if ! { [[ "${W_STATE[$wi]}" == "running" ]] && (( W_ASKING[wi] == 1 )); }; then
            sorted_pw[${#sorted_pw[@]}]="$wi"
          fi
        done

        for wi in "${sorted_pw[@]}"; do
          LIST_WORKER_ORDER[${#LIST_WORKER_ORDER[@]}]="$wi"
          render_list_worker_rows "$wi" "$columns" "$list_model_col_w"
          frame+="${LIST_ROW1}"$'\n'
          frame+="${LIST_ROW2}"$'\n'
        done
      fi
    done

    if (( all_managers == 1 && mi + 1 < nm )); then
      frame+=""$'\n'
    fi
  done

  frame+="${rule_line}"$'\n'
  local ftr_text=""
  if (( AUTO_CLOSE_PINNED == 1 )); then
    ftr_text="pinned · q quit"
  elif (( AUTO_CLOSE_COUNTING == 1 )); then
    if (( columns >= 80 )); then
      if (( TOTAL_WORKERS == 0 )); then
        ftr_text="Nothing running · closing in ${AUTO_CLOSE_REMAINING}s · p keep open · Enter close now"
      else
        ftr_text="All done · closing in ${AUTO_CLOSE_REMAINING}s · p keep open · Enter close now"
      fi
    else
      ftr_text="closing in ${AUTO_CLOSE_REMAINING}s · p keep · ⏎ close"
    fi
  else
    ftr_text="j/k select · i details · h history · g graph · q quit"
  fi
  trunc_str "$ftr_text" "$columns"
  if [[ -n "$dim" ]]; then
    frame+="${dim}${REPLY}${reset}"$'\n'
  else
    frame+="${REPLY}"$'\n'
  fi

  FRAME_TPL[0]="$frame"
  FRAME_TPL[1]="$frame"
  FRAME_TPL[2]="$frame"
  FRAME_TPL[3]="$frame"
  return 0
}

# Master-Detail Live View for [w] swarm.
# Strip leading model/profile selection boilerplate from worker title.
clean_worker_title() {
  local raw="${1:-}" cleaned=""
  cleaned="$raw"
  if [[ "$cleaned" =~ ^(Codex|Claude|OpenCode|Gemini|Grok)[[:space:]]+.*profile[.,:]?[[:space:]]* ]]; then
    cleaned="$(printf '%s' "$cleaned" | sed -E 's/^(Codex|Claude|OpenCode|Gemini|Grok)[[:space:]]+.*profile[.,:]?[[:space:]]*((High|Moderate|Low)[[:space:]]+risk[^.,]*[.,][[:space:]]*)?//')"
  fi
  cleaned="${cleaned#"${cleaned%%[![:space:]]*}"}"
  [[ -n "$cleaned" ]] || cleaned="$raw"
  REPLY="$cleaned"
}

# Summarize diff stat from a worker's patch file into REPLY (e.g. "3f +120/-18").
load_worker_diff_stat() {
  local i="$1" p="${W_PATCH[$1]:-}"
  REPLY=""
  [[ -n "$p" && -f "$p" && -r "$p" && -s "$p" ]] || return 0
  REPLY="$(awk '
    /^diff --git / { files++ }
    /^\+[^+]/ { add++ }
    /^-[^-]/ { del++ }
    END {
      if (files > 0 || add > 0 || del > 0) {
        printf "%df +%d/-%d", files+0, add+0, del+0
      }
    }
  ' "$p" 2>/dev/null || true)"
}

# Build concise failure reason from gates, verify, reason, and exit code into REPLY.
worker_failure_summary() {
  local i="$1" gates="${W_GATES[$1]:-}" failed_gates="" g=""
  REPLY=""
  if [[ -n "$gates" ]]; then
    local IFS=','
    for g in $gates; do
      case "$g" in
        *:fail) failed_gates+="${failed_gates:+,}${g%:fail}" ;;
      esac
    done
  fi
  if [[ -n "$failed_gates" ]]; then
    REPLY="gates fail: $failed_gates"
  elif [[ "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout ]]; then
    REPLY="verify ${W_VERIFY[$i]}"
  fi
  if [[ -n "${W_REASON[$i]:-}" ]]; then
    local r="${W_REASON[$i]}"
    if [[ -n "$REPLY" && "$r" != "$REPLY" ]]; then
      REPLY="$REPLY · $r"
    elif [[ -z "$REPLY" ]]; then
      REPLY="$r"
    fi
  elif [[ -n "${W_EXIT[$i]:-}" && "${W_EXIT[$i]}" != "0" ]]; then
    REPLY="${REPLY:+$REPLY · }exit ${W_EXIT[$i]}"
  fi
}

g2_sp() { REPLY="${SPACES_PAD:0:$1}"; }
g2_rep() { local s="" k; for (( k=0; k<$2; k++ )); do s+="$1"; done; REPLY="$s"; }

# Format one bordered row of exact inner width (iw): │ <text> │
g2_box_row() {
  local iw="$1" clr="$2" text="$3" bdr="$4"
  trunc_str "$text" "$iw"; pad_str "$REPLY" "$iw"
  REPLY="${bdr}│${reset} ${clr}${REPLY}${reset} ${bdr}│${reset}"
}

# Format a key-value row inside Live View box: │ Label    Value │
g2_kv_row() {
  local iw="$1" bdr="$2" label="$3" val="$4" clr="${5:-}" lw=9 vw
  vw=$(( iw - lw ))
  (( vw >= 8 )) || vw=8
  pad_str "$label" "$lw"; local lpad="$REPLY"
  trunc_str "$val" "$vw"; pad_str "$REPLY" "$vw"
  REPLY="${bdr}│${reset} ${dim}${lpad}${reset}${clr}${REPLY}${reset} ${bdr}│${reset}"
}

# Read last N non-empty sanitized lines from worker log into G2_TAIL_LINES.
g2_worker_tail() {
  local path="$1" max_n="${2:-4}" raw line parsed
  local fallback=()
  G2_TAIL_LINES=()
  [[ -n "$path" && -f "$path" && -r "$path" ]] || return 0
  raw="$(tail -n 40 "$path" 2>/dev/null | tr -d '\r' | sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g; s/[[:cntrl:]]//g')"
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -n "$line" ]] || continue
    fallback[${#fallback[@]}]="$line"
    if [[ "$line" == '{"type":'* ]]; then
      parsed=""
      if [[ "$line" =~ \"command\":\"([^\"]+)\" ]]; then
        parsed="\$ ${BASH_REMATCH[1]}"
      elif [[ "$line" =~ \"text\":\"([^\"]+)\" ]]; then
        parsed="${BASH_REMATCH[1]}"
      elif [[ "$line" == *'"turn.completed"'* ]]; then
        parsed="✓ turn completed"
      fi
      [[ -n "$parsed" ]] || continue
      line="$parsed"
    fi
    # Skip bare shell wrapper lines like "$ /bin/zsh -lc \" when other output exists.
    if [[ "$line" =~ ^\$[[:space:]]+(/bin/)?(z|ba)?sh[[:space:]]+-lc[[:space:]]+\\*$ ]]; then
      continue
    fi
    G2_TAIL_LINES[${#G2_TAIL_LINES[@]}]="$line"
  done <<< "$raw"
  if (( ${#G2_TAIL_LINES[@]} == 0 && ${#fallback[@]} > 0 )); then
    G2_TAIL_LINES=("${fallback[@]}")
  fi
  local cnt=${#G2_TAIL_LINES[@]}
  if (( cnt > max_n )); then
    G2_TAIL_LINES=("${G2_TAIL_LINES[@]:$(( cnt - max_n )):$max_n}")
  fi
}

# Compute worker icon, color, and human status label into G2_ICON, G2_CLR, G2_STATUS.
g2_worker_status() {
  local i="$1"
  resolve_worker_state "$i"
  G2_CLR="$ST_COLOR"
  G2_STATUS="$ST_PLAIN"
  case "${W_STATE[$i]}" in pending|running|completed|failed|lost|stopped) G2_STATUS="${G2_STATUS#* }";; esac
  G2_ICON="○"
  case "${W_STATE[$i]}" in
    running) G2_ICON="●";;
    completed) G2_ICON="✓";;
    failed|lost)
      G2_ICON="✗"
      if [[ "${W_STATE[$i]}" == failed && -n "${W_EXIT[$i]:-}" && "${W_EXIT[$i]}" != "0" ]]; then
        G2_STATUS="failed (exit ${W_EXIT[$i]})"
      fi
      ;;
    stopped) G2_ICON="■";;
  esac
  if [[ "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout ]]; then
    G2_ICON="✗"; G2_STATUS="verify ${W_VERIFY[$i]}"; G2_CLR="$c_failed"
  fi
  if [[ -n "${W_SCOPE_VIOLATION[$i]:-}" ]]; then
    G2_ICON="✗"; G2_STATUS="scope err"; G2_CLR="$c_failed"
  fi
  [[ "$G2_CLR" != "@@ASK_CLR@@" ]] || G2_CLR="$c_asking"
  if [[ "${W_ASKING[$i]:-0}" == 1 ]]; then
    G2_ICON="?"; G2_STATUS="waiting on you"; G2_CLR="$c_asking"
  elif [[ "${W_MERGE_STATE[$i]:-}" == merged ]]; then
    G2_ICON="✓"; G2_STATUS="merged"; G2_CLR="$c_completed"
  elif [[ "${W_MERGE_STATE[$i]:-}" == discarded ]]; then
    G2_ICON="–"; G2_STATUS="discarded"; G2_CLR="$dim"
  elif [[ "${W_STATE[$i]}" == completed && -n "${W_WORKTREE[$i]:-}" && "${W_VERIFY[$i]:-}" != fail && "${W_VERIFY[$i]:-}" != timeout ]]; then
    G2_ICON="◆"; G2_STATUS="ready to merge"; G2_CLR="$c_asking"
  fi
}

# Build a compact live sub-line for worker i (question / scope / failure / activity / changes / title).
g2_worker_subline() {
  local i="$1" h t=""
  if [[ "${W_ASKING[$i]:-0}" == 1 ]]; then
    for (( h=${#H_TS[@]}-1; h>=0; h-- )); do
      if [[ "${H_TYPE[$h]}" == QUESTION && "${H_FROM[$h]}" == "${W_NAME[$i]}" ]]; then
        clean_msg_preview QUESTION "${H_BODY[$h]}"; REPLY="? $REPLY"; return
      fi
    done
  fi
  if [[ -n "${W_SCOPE_VIOLATION[$i]:-}" ]]; then
    REPLY="✗ scope: ${W_SCOPE_VIOLATION[$i]}"; return
  fi
  if [[ "${W_STATE[$i]}" == failed || "${W_STATE[$i]}" == lost || "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout ]]; then
    worker_failure_summary "$i"; local freason="$REPLY"
    load_worker_diff_stat "$i"; local dstat="$REPLY"
    if [[ -n "$freason" && -n "$dstat" ]]; then
      REPLY="✗ $freason · $dstat"; return
    elif [[ -n "$freason" ]]; then
      REPLY="✗ $freason"; return
    elif [[ -n "$dstat" ]]; then
      REPLY="$dstat"; return
    fi
  fi
  if [[ "${W_STATE[$i]}" == running ]]; then
    if (( W_IS_STALE[i] == 1 )); then
      fmt_elapsed_short "${W_OUT_AGE[$i]}"; t="⏸ idle $REPLY"
      [[ -z "${W_ACTIVITY[$i]:-}" ]] || t+=" · ${W_ACTIVITY[$i]}"
    elif [[ -n "${W_ACTIVITY[$i]:-}" ]]; then
      t="§ ${W_ACTIVITY[$i]}"
    elif [[ -n "${W_TITLE[$i]:-}" ]]; then
      clean_worker_title "${W_TITLE[$i]}"
      t="§ ${REPLY}"
    else
      t="§ running"
    fi
    REPLY="$t"; return
  fi
  load_report_facts "$i"; local chg="${REPLY_CHANGED:-}"
  load_worker_diff_stat "$i"; local dstat="$REPLY"
  if [[ -n "$dstat" && -n "$chg" ]]; then
    REPLY="$dstat · $chg"; return
  elif [[ -n "$chg" ]]; then
    REPLY="$chg"; return
  elif [[ -n "$dstat" ]]; then
    REPLY="$dstat"; return
  fi
  if [[ -n "${W_TITLE[$i]:-}" ]]; then
    clean_worker_title "${W_TITLE[$i]}"; return
  fi
  if [[ -n "${W_OWNED[$i]:-}" ]]; then
    REPLY="owns: ${W_OWNED[$i]//,/, }"; return
  fi
  REPLY=""
}

build_g2_frame() {
  local columns="$1" lines="$2" rule_line="$3"
  local i j k f r row frame text state model tier plan="No plan"
  local n="${#W_NAME[@]}" nh="${#H_TS[@]}"
  local td=0 tt=0 passed=0 checked=0 scope="clean"
  local manager_state="on call" worker_model="" manager_model="" max_count=0 count
  local headers=() done_ids=() ordered=() ordered_rank=()
  local g2_step="done" g2_step_index=4 needs_review=0 active_workers=0
  local swarm_header="" dag=() data=() conversation=()
  local G2_ICON G2_CLR G2_STATUS G2_TAIL_LINES=()

  swarm_facts "$columns" "$lines"

  local newest=-1
  for (( i=0; i<n; i++ )); do
    if (( newest < 0 )) || (( W_STARTED[i] > W_STARTED[newest] )); then newest=$i; fi
  done
  local parsed_tasks="" task_line task_id
  if (( newest >= 0 )); then
    plan="${W_PLAN_NAME[$newest]:-No plan}"
    resolve_plan_file "${W_PLAN_PATH[$newest]:-}"
    if [[ -n "$REPLY" ]]; then parse_plan_tasks "$REPLY"; parsed_tasks="$REPLY"; fi
  fi
  if [[ -n "$parsed_tasks" ]]; then
    while IFS= read -r task_line; do
      task_id="${task_line%%$'\t'*}"; [[ -n "$task_id" ]] || continue
      tt=$(( tt + 1 ))
      for (( j=0; j<n; j++ )); do
        if [[ "${W_PLAN_NAME[$j]}" == "$plan" && "${W_NAME[$j]}" == "$task_id" ]]; then
          if [[ "${W_STATE[$j]}" == completed && "${W_VERIFY[$j]:-}" != fail && "${W_VERIFY[$j]:-}" != timeout ]]; then
            td=$(( td + 1 ))
          fi
          break
        fi
      done
    done <<< "$parsed_tasks"
  else
    tt=$n; td=$COMPLETED_COUNT
  fi

  local rank wi attn_n=0 run_n=0 done_n=0
  for rank in 0 1 2 3 4; do
    for (( i=0; i<n; i++ )); do
      wi=4
      case "${W_MERGE_STATE[$i]:-}" in
        merged|discarded) wi=4 ;;
        *)
          if [[ "${W_ASKING[$i]:-0}" == 1 ]]; then wi=0
          elif [[ "${W_STATE[$i]}" == failed || "${W_STATE[$i]}" == lost || "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout || -n "${W_SCOPE_VIOLATION[$i]:-}" ]]; then wi=1
          elif [[ "${W_STATE[$i]}" == completed && -n "${W_WORKTREE[$i]:-}" ]]; then wi=2
          elif [[ "${W_STATE[$i]}" == running ]]; then wi=3
          elif [[ "${W_STATE[$i]}" == completed ]]; then wi=4; fi
          ;;
      esac
      if (( wi == rank )); then
        case "${g2_filter_mode:-0}" in
          1) (( wi <= 2 )) || continue ;;
          2) (( wi == 1 )) || continue ;;
          3) (( wi == 2 )) || continue ;;
          4) (( wi == 3 )) || continue ;;
        esac
        ordered[${#ordered[@]}]="$i"
        ordered_rank[${#ordered_rank[@]}]="$wi"
        if (( wi <= 2 )); then attn_n=$(( attn_n + 1 ))
        elif (( wi == 3 )); then run_n=$(( run_n + 1 ))
        else done_n=$(( done_n + 1 )); done_ids[${#done_ids[@]}]="${W_NAME[$i]}"; fi
      fi
    done
  done

  for (( i=0; i<n; i++ )); do
    if [[ "${W_STATE[$i]}" == running || "${W_ASKING[$i]:-0}" == 1 ]]; then active_workers=1; fi
    case "${W_STATE[$i]}" in
      failed|lost) needs_review=1;;
      completed) case "${W_MERGE_STATE[$i]:-}" in merged|discarded) ;; *) needs_review=1;; esac;;
    esac
    [[ "${W_VERIFY[$i]:-}" != "pass" ]] || passed=$(( passed + 1 ))
    case "${W_VERIFY[$i]:-}" in pass|fail|FAIL) checked=$(( checked + 1 ));; esac
    case "${W_SCOPE_VIOLATION[$i]:-}" in 1|true|yes) scope="violation";; esac
    model="${W_MODEL[$i]:-}"; tier="${W_MODEL_TIER[$i]:-}"
    if [[ -n "$model" ]]; then
      count=0
      for (( j=0; j<n; j++ )); do [[ "${W_MODEL[$j]:-}" != "$model" ]] || count=$(( count + 1 )); done
      if (( count > max_count )); then max_count=$count; worker_model="$model"; fi
      if [[ "$tier" == strong && -z "$manager_model" ]]; then manager_model="$model"; fi
    fi
  done
  if (( n == 0 )); then
    if (( ${#P_NAME[@]} == 0 )); then g2_step="plan"; g2_step_index=0
    else g2_step="dispatch"; g2_step_index=1; fi
  elif (( active_workers )); then g2_step="workers"; g2_step_index=2
  elif (( needs_review )); then g2_step="review"; g2_step_index=3; fi
  (( RUNNING_COUNT > 0 || n == 0 )) || manager_state="review"

  local mm="${manager_model:-MANAGER}" wm="${worker_model:-WORKERS}"
  [[ -z "$manager_model" ]] || { fmt_short_model "$manager_model" 16; mm="$REPLY"; }
  [[ -z "$worker_model" ]] || { fmt_short_model "$worker_model" 16; wm="$REPLY"; }
  text="SQUAD-DEVKIT ORCHESTRATION · $mm PLANS · $wm SWARMS"
  clamp_line "${bold}SQUAD-DEVKIT ORCHESTRATION${reset} · ${c_manager}$mm PLANS${reset} · ${c_running}$wm SWARMS${reset}" "$columns"
  headers[0]="$REPLY"
  headers[1]="$swarm_header"

  local step_text="" step_label step_colour step_mark step_index=0
  local step_labels=("Plan" "Dispatch" "Workers" "Review & merge" "Done")
  for step_label in "${step_labels[@]}"; do
    if (( step_index < g2_step_index )); then step_mark="✓"; step_colour="$c_completed"
    elif (( step_index == g2_step_index )); then step_mark="▶"; step_colour="${bold}${c_running}"
    else step_mark="○"; step_colour="$dim"; fi
    step_text+="${step_text:+ › }${step_colour}${step_mark} ${step_label}${reset}"
    step_index=$(( step_index + 1 ))
  done
  step_text+=" · ${c_manager}${MANAGER_ID}${reset} (${manager_state})"
  case "${g2_filter_mode:-0}" in
    1) step_text+=" · ${c_asking}[filter: attention]${reset}" ;;
    2) step_text+=" · ${c_failed}[filter: failed]${reset}" ;;
    3) step_text+=" · ${c_asking}[filter: unmerged]${reset}" ;;
    4) step_text+=" · ${c_running}[filter: running]${reset}" ;;
  esac
  clamp_line "$step_text" "$columns"
  headers[2]="$REPLY"

  local header_count=3
  (( lines >= 20 )) || header_count=2
  local log_count="${SQUAD_ORCHESTRATION_FLOW_LINES:-4}"
  [[ "$log_count" =~ ^[0-9]+$ ]] || log_count=4
  (( lines >= 30 )) || log_count=2
  (( lines >= 20 )) || log_count=1
  local footer_rows=$(( 1 + (once == 0 ? 1 : 0) ))
  local conv_rows=$(( 1 + log_count + 1 ))
  local body_h=$(( lines - header_count - conv_rows - footer_rows ))
  (( body_h >= 6 )) || body_h=6

  # Build Live View detail rows for selected_index.
  local sel_i="$selected_index"
  local lv_title="LIVE VIEW > ${selected_id:-no worker}"
  local lv_rows=() lv_clrs=()
  if (( sel_i >= 0 )); then
    g2_worker_status "$sel_i"
    local e_str="--:--" out_str=""
    [[ "${W_ELAPSED[$sel_i]:-}" =~ ^[0-9]+$ ]] && printf -v e_str '%02d:%02d' $(( W_ELAPSED[sel_i] / 60 )) $(( W_ELAPSED[sel_i] % 60 ))
    if [[ "${W_STATE[$sel_i]}" == running && -n "${W_OUT_AGE[$sel_i]:-}" ]]; then
      fmt_elapsed_short "${W_OUT_AGE[$sel_i]}"
      if (( W_IS_STALE[sel_i] == 1 )); then out_str=" · idle $REPLY ⚠"
      else out_str=" · out ${REPLY} ago"; fi
    fi
    local spin_tag=""; [[ "${W_STATE[$sel_i]}" != running ]] || spin_tag=" (§)"
    local merge_tag=""
    if [[ -n "${W_MERGE_STATE[$sel_i]:-}" && "$G2_STATUS" != "${W_MERGE_STATE[$sel_i]}" && "$G2_STATUS" != "ready to merge" ]]; then
      merge_tag=" · ${W_MERGE_STATE[$sel_i]}"
    fi
    lv_rows+=("Status   |${G2_ICON} ${G2_STATUS}${spin_tag}${merge_tag} · ${e_str}${out_str}"); lv_clrs+=("$G2_CLR")
    local r_model="${W_MODEL[$sel_i]:-${W_MODEL_TIER[$sel_i]:-unknown}}"
    local r_meta="attempt ${W_ATTEMPT[$sel_i]:-1}"
    [[ -z "${W_LOOP_MAX[$sel_i]:-}" ]] || r_meta+=" · loop ${W_LOOP_ITER[$sel_i]:-0}/${W_LOOP_MAX[$sel_i]}"
    [[ -z "${W_SANDBOX[$sel_i]:-}" ]] || r_meta+=" · ${W_SANDBOX[$sel_i]}"
    lv_rows+=("Runner   |${W_ENGINE[$sel_i]:-unknown} · ${r_model} · ${r_meta}"); lv_clrs+=("")
    fmt_human_count "${W_TOK[$sel_i]:-0}"; local wtok="$REPLY"
    local wcost="cost unknown"
    if [[ "${W_COST_STATUS[$sel_i]:-unknown}" != unknown && -n "${W_COST[$sel_i]:-}" ]]; then
      local ctag="reported"; [[ "${W_COST_STATUS[$sel_i]}" != estimated ]] || ctag="est"
      wcost="\$${W_COST[$sel_i]} (${ctag})"
    fi
    lv_rows+=("Usage    |${wtok} tokens · ${wcost}"); lv_clrs+=("")
    clean_worker_title "${W_TITLE[$sel_i]:-No title}"
    lv_rows+=("Task     |${REPLY}"); lv_clrs+=("")
    if [[ "${W_STATE[$sel_i]}" == failed || "${W_STATE[$sel_i]}" == lost || "${W_STATE[$sel_i]}" == stopped || "${W_VERIFY[$sel_i]:-}" == fail || "${W_VERIFY[$sel_i]:-}" == timeout ]]; then
      worker_failure_summary "$sel_i"
      [[ -z "$REPLY" ]] || { lv_rows+=("Reason   |${REPLY}"); lv_clrs+=("$c_failed"); }
    fi
    if [[ -n "${W_ACTIVITY[$sel_i]:-}" ]]; then
      lv_rows+=("Activity |${W_ACTIVITY[$sel_i]}"); lv_clrs+=("$c_running")
    fi
    local wowned="${W_OWNED[$sel_i]:-none}" wscope="ok"
    case "${W_SCOPE_VIOLATION[$sel_i]:-}" in ''|0|false|no) ;; *) wscope="VIOLATION (${W_SCOPE_VIOLATION[$sel_i]})";; esac
    lv_rows+=("Scope    |${wowned} · scope ${wscope}"); lv_clrs+=("")
    local wgates="${W_GATES[$sel_i]:-}"
    if [[ -n "$wgates" ]]; then
      wgates="${wgates//:pass/ ✓}"; wgates="${wgates//:fail/ ✗}"; wgates="${wgates//:skip/ –}"
      lv_rows+=("Gates    |${wgates}"); lv_clrs+=("")
    fi
    load_report_facts "$sel_i"
    load_worker_diff_stat "$sel_i"; local dstat="$REPLY"
    local chg_val=""
    if [[ -n "$dstat" && -n "${REPLY_CHANGED:-}" ]]; then
      chg_val="${dstat} · ${REPLY_CHANGED}"
    elif [[ -n "$dstat" ]]; then
      chg_val="$dstat"
    elif [[ -n "${REPLY_CHANGED:-}" ]]; then
      chg_val="${REPLY_CHANGED}"
    fi
    if [[ -n "$chg_val" ]]; then
      lv_rows+=("Changes  |${chg_val}"); lv_clrs+=("")
    fi
    local tail_n=4
    (( body_h >= 22 )) && tail_n=6
    (( body_h >= 16 )) || tail_n=2
    g2_worker_tail "${W_LOG[$sel_i]:-}" "$tail_n"
    lv_rows+=("RAW|${dim}Live output (tail):${reset}"); lv_clrs+=("")
    if (( ${#G2_TAIL_LINES[@]} > 0 )); then
      for text in "${G2_TAIL_LINES[@]}"; do
        lv_rows+=("RAW|  ${text}"); lv_clrs+=("$dim")
      done
    else
      lv_rows+=("RAW|  (no live log output)"); lv_clrs+=("$dim")
    fi
    local act_next=""
    worker_next_action "$sel_i"
    case "$REPLY" in
      answer) act_next="squad send … ${W_NAME[$sel_i]}";;
      fix) act_next="fix round: squad-worker ${W_NAME[$sel_i]} …";;
      resume) act_next="squad-worker --resume ${W_NAME[$sel_i]}";;
      merge) act_next="review diff [d], then squad-worker --merge ${W_NAME[$sel_i]}";;
      wait|done) act_next="$REPLY";;
      *) act_next="none";;
    esac
    lv_rows+=("Next     |${act_next}"); lv_clrs+=("$bold")
    lv_rows+=("Actions  |[d] diff  [r] report  [m] monitor  [i] details"); lv_clrs+=("$dim")
  else
    lv_rows+=("Status   |No workers yet · waiting for dispatch"); lv_clrs+=("$dim")
    lv_rows+=("Next     |wait"); lv_clrs+=("")
  fi

  local body_lines=()
  if (( columns >= 110 && body_h >= 14 )); then
    # 2-column Master-Detail Live View
    local lw=$(( columns * 56 / 100 ))
    (( lw >= 56 )) || lw=56
    (( lw <= 88 )) || lw=88
    local rw=$(( columns - lw - 1 ))
    local liw=$(( lw - 4 )) riw=$(( rw - 4 ))

    # Left column: PLAN DAG (top) + WORKERS live list (bottom)
    local left_col=()
    if (( ${#T_ID[@]} == 0 )); then
      local dag_line="PLAN DAG · no plan tasks"
      [[ -z "${SWARM_STATE_BREAKDOWN:-}" ]] || dag_line+=" (${SWARM_STATE_BREAKDOWN})"
      clamp_line "$dag_line" "$lw"
      left_col+=("${dim}${REPLY}${reset}")
    else
      local dag_max=2
      (( body_h >= 20 )) || dag_max=1
      local dag_show=${#dag[@]}
      (( dag_show <= dag_max )) || dag_show=$dag_max
      g2_rep "─" $(( lw - 12 )); left_col+=("${c_completed}┌ PLAN DAG ${REPLY}┐${reset}")
      for (( j=0; j<dag_show; j++ )); do
        g2_box_row "$liw" "$c_completed" "${dag[$j]}" "$c_completed"
        left_col+=("$REPLY")
      done
      g2_rep "─" $(( lw - 2 )); left_col+=("${c_completed}└${REPLY}┘${reset}")
    fi

    local list_box_h=$(( body_h - ${#left_col[@]} ))
    local list_inner_h=$(( list_box_h - 2 ))
    (( list_inner_h >= 2 )) || list_inner_h=2
    local m_lines=() m_clrs=() sel_row=0 last_grp=-1 grp
    if (( ${#ordered[@]} == 0 )); then
      case "${g2_filter_mode:-0}" in
        1) m_lines+=("No workers needing attention · press [f] for all"); m_clrs+=("$dim") ;;
        2) m_lines+=("No failed workers · press [F] to cycle filter"); m_clrs+=("$dim") ;;
        3) m_lines+=("No unmerged workers · press [F] to cycle filter"); m_clrs+=("$dim") ;;
        4) m_lines+=("No running workers · press [F] to cycle filter"); m_clrs+=("$dim") ;;
        *) m_lines+=("No workers yet · waiting for dispatch"); m_clrs+=("$dim") ;;
      esac
    else
      local show_sub=1
      (( list_inner_h >= 8 )) || show_sub=0
      for (( k=0; k<${#ordered[@]}; k++ )); do
        i="${ordered[$k]}"
        wi="${ordered_rank[$k]}"
        grp=2
        (( wi > 2 )) || grp=0
        (( wi != 3 )) || grp=1
        if (( grp != last_grp )); then
          last_grp=$grp
          case "$grp" in
            0) m_lines+=("⚠ NEEDS ATTENTION ($attn_n)"); m_clrs+=("${bold}${c_asking}");;
            1) m_lines+=("● RUNNING ($run_n)"); m_clrs+=("${bold}${c_running}");;
            2) m_lines+=("✓ DONE / MERGED ($done_n)"); m_clrs+=("${bold}${c_completed}");;
          esac
        fi
        [[ "${W_NAME[$i]}" != "$selected_id" ]] || sel_row=${#m_lines[@]}
        g2_worker_status "$i"
        local mark=" "; [[ "${W_NAME[$i]}" != "$selected_id" ]] || mark="▶"
        local m_e="     " m_tok="" m_out=""
        [[ "${W_ELAPSED[$i]:-}" =~ ^[0-9]+$ ]] && printf -v m_e '%02d:%02d' $(( W_ELAPSED[i] / 60 )) $(( W_ELAPSED[i] % 60 ))
        if (( ${W_TOK[$i]:-0} > 0 )); then fmt_human_count "${W_TOK[$i]}"; m_tok=" · ${REPLY}"; fi
        if [[ "${W_STATE[$i]}" == running && -n "${W_OUT_AGE[$i]:-}" ]]; then
          fmt_elapsed_short "${W_OUT_AGE[$i]}"
          if (( W_IS_STALE[i] == 1 )); then m_out=" · idle $REPLY"; else m_out=" · out ${REPLY}"; fi
        fi
        fmt_short_model "${W_MODEL[$i]:-}" 12; local smod="$REPLY"
        pad_str "${W_NAME[$i]}" 15; local pname="$REPLY"
        pad_str "$smod" 12; local pmod="$REPLY"
        local row_clr="$G2_CLR"
        [[ "${W_NAME[$i]}" != "$selected_id" ]] || row_clr="${bold}${G2_CLR}"
        m_lines+=("${mark} ${G2_ICON} ${pname} ${pmod} ${m_e}${m_tok}${m_out}")
        m_clrs+=("$row_clr")
        if (( show_sub == 1 && grp < 2 )); then
          g2_worker_subline "$i"
          [[ -z "$REPLY" ]] || { m_lines+=("    └─ ${REPLY}"); m_clrs+=("$dim"); }
        fi
      done
    fi

    # Scroll window around sel_row
    local m_total=${#m_lines[@]} m_start=0 m_end
    if (( m_total > list_inner_h )); then
      m_start=$(( sel_row - list_inner_h / 2 ))
      (( m_start >= 0 )) || m_start=0
      if (( m_start + list_inner_h > m_total )); then m_start=$(( m_total - list_inner_h )); fi
      (( m_start >= 0 )) || m_start=0
    fi
    m_end=$(( m_start + list_inner_h ))
    (( m_end <= m_total )) || m_end=$m_total

    local w_hdr=" WORKERS (${#ordered[@]}/${n}) · live telemetry "
    case "${g2_filter_mode:-0}" in
      1) w_hdr=" WORKERS (${#ordered[@]}/${n}) · attention only " ;;
      2) w_hdr=" WORKERS (${#ordered[@]}/${n}) · failed only " ;;
      3) w_hdr=" WORKERS (${#ordered[@]}/${n}) · unmerged only " ;;
      4) w_hdr=" WORKERS (${#ordered[@]}/${n}) · running only " ;;
    esac
    g2_rep "─" $(( lw - 2 - ${#w_hdr} )); left_col+=("┌${w_hdr}${REPLY}┐")
    for (( r=m_start; r<m_end; r++ )); do
      g2_box_row "$liw" "${m_clrs[$r]}" "${m_lines[$r]}" ""
      left_col+=("$REPLY")
    done
    while (( ${#left_col[@]} < body_h - 1 )); do
      g2_box_row "$liw" "" "" ""
      left_col+=("$REPLY")
    done
    local scroll_ftr=""
    if (( m_total > list_inner_h )); then
      scroll_ftr=" ${m_start}-$(( m_end ))/${m_total} "
    fi
    g2_rep "─" $(( lw - 2 - ${#scroll_ftr} )); left_col+=("└${scroll_ftr}${REPLY}┘")

    # Right column: LIVE VIEW > selected_id (exact height body_h)
    local right_col=() r_inner_h=$(( body_h - 2 ))
    local lv_hdr=" ${lv_title} "
    if (( ${#lv_hdr} > rw - 4 )); then trunc_str "$lv_hdr" $(( rw - 4 )); lv_hdr="$REPLY"; fi
    g2_rep "─" $(( rw - 2 - ${#lv_hdr} )); right_col+=("${c_running}┌${lv_hdr}${REPLY}┐${reset}")
    local r_added=0 item keyp valp
    for (( r=0; r<${#lv_rows[@]} && r_added < r_inner_h; r++ )); do
      item="${lv_rows[$r]}"
      keyp="${item%%|*}"
      valp="${item#*|}"
      if [[ "$keyp" == "RAW" ]]; then
        g2_box_row "$riw" "${lv_clrs[$r]}" "$valp" "$c_running"
      else
        g2_kv_row "$riw" "$c_running" "$keyp" "$valp" "${lv_clrs[$r]}"
      fi
      right_col+=("$REPLY")
      r_added=$(( r_added + 1 ))
    done
    while (( r_added < r_inner_h )); do
      g2_box_row "$riw" "" "" "$c_running"
      right_col+=("$REPLY")
      r_added=$(( r_added + 1 ))
    done
    local rev_txt=" verify ${passed}/${checked} · scope ${scope} "
    if (( ${#rev_txt} > rw - 4 )); then trunc_str "$rev_txt" $(( rw - 4 )); rev_txt="$REPLY"; fi
    g2_rep "─" $(( rw - 2 - ${#rev_txt} )); right_col+=("${c_running}└${rev_txt}${REPLY}┘${reset}")

    for (( r=0; r<body_h; r++ )); do
      body_lines+=("${left_col[$r]} ${right_col[$r]}")
    done
  else
    # Compact / Narrow stacked Live View
    local bw=$columns biw=$(( columns - 4 ))
    if (( lines < 24 )); then
      clamp_line "PLAN DAG: ${dag[0]:-none}" "$columns"; body_lines+=("${c_completed}${REPLY}${reset}")
      clamp_line "WORKERS (${#ordered[@]}/${n}):" "$columns"; body_lines+=("${bold}${REPLY}${reset}")
      for (( k=0; k<${#ordered[@]} && ${#body_lines[@]} < body_h - 3; k++ )); do
        i="${ordered[$k]}"
        g2_worker_status "$i"
        local mark=" "; [[ "${W_NAME[$i]}" != "$selected_id" ]] || mark=">"
        clamp_line "${mark} ${G2_ICON} ${W_NAME[$i]} [${G2_STATUS}] ${W_TITLE[$i]:-${W_ACTIVITY[$i]:-}}" "$columns"
        body_lines+=("${G2_CLR}${REPLY}${reset}")
      done
      clamp_line "${lv_title}" "$columns"; body_lines+=("${bold}${REPLY}${reset}")
      for (( r=0; r<${#lv_rows[@]} && ${#body_lines[@]} < body_h; r++ )); do
        item="${lv_rows[$r]}"; keyp="${item%%|*}"; valp="${item#*|}"
        case "$keyp" in
          Status*|Activity*|Next*) clamp_line "${keyp}${valp}" "$columns"; body_lines+=("$REPLY");;
        esac
      done
    else
      if (( ${#T_ID[@]} == 0 )); then
        local dag_line="PLAN DAG · no plan tasks"
        [[ -z "${SWARM_STATE_BREAKDOWN:-}" ]] || dag_line+=" (${SWARM_STATE_BREAKDOWN})"
        clamp_line "$dag_line" "$bw"
        body_lines+=("${dim}${REPLY}${reset}")
      else
        g2_rep "─" $(( bw - 12 )); body_lines+=("${c_completed}┌ PLAN DAG ${REPLY}┐${reset}")
        g2_box_row "$biw" "$c_completed" "${dag[0]:-No plan tasks}" "$c_completed"; body_lines+=("$REPLY")
        g2_rep "─" $(( bw - 2 )); body_lines+=("${c_completed}└${REPLY}┘${reset}")
      fi

      local max_w_rows=$(( (body_h - 8) / 2 ))
      (( max_w_rows >= 2 )) || max_w_rows=2
      local w_start=0 w_sel=0
      for (( k=0; k<${#ordered[@]}; k++ )); do
        [[ "${W_NAME[${ordered[$k]}]}" != "$selected_id" ]] || { w_sel=$k; break; }
      done
      if (( ${#ordered[@]} > max_w_rows )); then
        w_start=$(( w_sel - max_w_rows / 2 ))
        (( w_start >= 0 )) || w_start=0
        if (( w_start + max_w_rows > ${#ordered[@]} )); then w_start=$(( ${#ordered[@]} - max_w_rows )); fi
      fi
      local w_end=$(( w_start + max_w_rows )); (( w_end <= ${#ordered[@]} )) || w_end=${#ordered[@]}
      local w_hdr=" WORKERS (${#ordered[@]}/${n}) "
      (( ${#ordered[@]} <= max_w_rows )) || w_hdr=" WORKERS (${#ordered[@]}/${n}) · $(( w_start + 1 ))-${w_end} "
      case "${g2_filter_mode:-0}" in
        1) w_hdr+="· attention only " ;;
        2) w_hdr+="· failed only " ;;
        3) w_hdr+="· unmerged only " ;;
        4) w_hdr+="· running only " ;;
      esac
      g2_rep "─" $(( bw - 2 - ${#w_hdr} )); body_lines+=("┌${w_hdr}${REPLY}┐")
      for (( k=w_start; k<w_end; k++ )); do
        i="${ordered[$k]}"
        g2_worker_status "$i"
        local mark=" "; [[ "${W_NAME[$i]}" != "$selected_id" ]] || mark="▶"
        g2_worker_subline "$i"; local sub="$REPLY"
        g2_box_row "$biw" "$G2_CLR" "${mark} ${G2_ICON} ${W_NAME[$i]} [${G2_STATUS}] ${sub}" ""
        body_lines+=("$REPLY")
      done
      (( ${#ordered[@]} > 0 )) || { g2_box_row "$biw" "$dim" "No workers yet" ""; body_lines+=("$REPLY"); }
      g2_rep "─" $(( bw - 2 )); body_lines+=("└${REPLY}┘")

      local lv_hdr=" ${lv_title} "
      if (( ${#lv_hdr} > bw - 4 )); then trunc_str "$lv_hdr" $(( bw - 4 )); lv_hdr="$REPLY"; fi
      g2_rep "─" $(( bw - 2 - ${#lv_hdr} )); body_lines+=("${c_running}┌${lv_hdr}${REPLY}┐${reset}")
      local rem_h=$(( body_h - ${#body_lines[@]} - 1 ))
      for (( r=0; r<${#lv_rows[@]} && rem_h > 0; r++ )); do
        item="${lv_rows[$r]}"; keyp="${item%%|*}"; valp="${item#*|}"
        if [[ "$keyp" == "RAW" ]]; then
          g2_box_row "$biw" "${lv_clrs[$r]}" "$valp" "$c_running"
        else
          g2_kv_row "$biw" "$c_running" "$keyp" "$valp" "${lv_clrs[$r]}"
        fi
        body_lines+=("$REPLY")
        rem_h=$(( rem_h - 1 ))
      done
      g2_rep "─" $(( bw - 2 )); body_lines+=("${c_running}└${REPLY}┘${reset}")
    fi
  fi

  local stream="live · §"
  (( once == 0 )) || stream="once"
  text=" CONVERSATION [ stream: $stream ] "; display_width "$text"; g2_rep "─" $(( columns - DW > 0 ? columns - DW : 0 ))
  [[ "$g2_step" != "done" ]] || text="${text//§/✓}"
  local loghead="${text//§/@@SPIN@@}${dim}${REPLY}${reset}"

  fmt_human_count "${TOTAL_TOKENS:-0}"; local status_tokens="$REPLY"
  local status="workers [ $RUNNING_COUNT running ]   tasks [ $td/$tt done ]   manager [ $manager_state ]   tokens [ $status_tokens ]"
  display_width "$status"
  if (( DW > columns )); then
    status="workers [ $RUNNING_COUNT running ] · tasks $td/$tt · $status_tokens tok"
  fi

  local conv_start=$(( ${#conversation[@]} - 1 - log_count ))
  (( conv_start >= 0 )) || conv_start=0

  for (( f=0; f<4; f++ )); do
    frame=""
    for (( i=0; i<header_count; i++ )); do frame+="${headers[$i]}"$'\n'; done
    for (( r=0; r<${#body_lines[@]}; r++ )); do
      text="${body_lines[$r]//§/@@SPIN@@}"
      clamp_line "$text" "$columns"; frame+="$REPLY"$'\n'
    done
    clamp_line "$loghead" "$columns"; frame+="$REPLY"$'\n'
    for (( i=conv_start; i<${#conversation[@]}; i++ )); do
      text="${conversation[$i]}"
      if [[ -n "$selected_id" && ( "$text" == *" ${selected_id}→"* || "$text" == *"→$selected_id "* ) ]]; then text="${bold}$text${reset}"; fi
      clamp_line "$text" "$columns"; frame+="$REPLY"$'\n'
    done
    clamp_line "$status" "$columns"; frame+="$REPLY"$'\n'
    if (( once == 0 )); then
      local flabel="[f] attention"
      case "${g2_filter_mode:-0}" in
        1) flabel="[f] show all" ;;
        2) flabel="[F] failed" ;;
        3) flabel="[F] unmerged" ;;
        4) flabel="[F] running" ;;
      esac
      text="[c] cards  [g] graph  ${reset}${bold}[w] swarm${reset}${dim}  ${flabel}  [d] diff  [i] details  [q] quit"
      (( columns >= 65 )) || text="[c] [g] ${reset}${bold}[w]${reset}${dim} [f] [i] [q]"
      clamp_line "${dim}${text}${reset}" "$columns"
      frame+="$REPLY"$'\n'
    fi
    FRAME_TPL[$f]="$frame"
  done
}

# Swarm facts use the existing worker, plan and history data.
swarm_state() {
  local i="$1"
  worker_next_action "$i"
  case "$REPLY" in
    answer) REPLY='? waiting on you';;
    fix) if [[ "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout ]]; then REPLY='✗ verify fail'; else REPLY='✗ failed'; fi;;
    merge) REPLY='◆ ready to merge';;
    done) REPLY='✓merged';;
    wait) REPLY='● running'; [[ -z "${W_LOOP_MAX[$i]:-}" ]] || REPLY+=" loop ${W_LOOP_ITER[$i]}/${W_LOOP_MAX[$i]:-?}";;
    *) REPLY="○ ${W_STATE[$i]:-ready}";;
  esac
}

swarm_preview() {
  local type="$1" body="$2"
  case "$type" in
    done|completed) REPLY='done'; case "$body" in *[Vv]erify*pass*) REPLY+=' · verify pass';; *[Vv]erify*fail*) REPLY+=' · verify fail';; esac;;
    failed) REPLY='failed';;
    stopped) REPLY='stopped';;
    brief) REPLY="brief: $body";;
    *) clean_msg_preview "$type" "$body";;
  esac
  REPLY="$(printf '%s' "$REPLY" | sed -E 's/[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}//g; s@/[^[:space:]]*@@g; s/[[:space:]]+/ /g')"
}

swarm_facts() {
  local columns="$1" lines="$2" mw="$1" n=${#W_NAME[@]} i j d newest=-1 plan='No plan' path='' mode=manual
  local running=0 done=0 known=0 unknown=0 estimated=0 sum=0 cost='' text='' state='' dep blocked found
  local waiting_names='' other='' maxdepth=0 rank wi urgent=-1
  local st_run=0 st_ask=0 st_fail=0 st_vfail=0 st_ready=0 st_merged=0
  for (( i=0; i<n; i++ )); do
    if (( newest < 0 )) || (( W_STARTED[i] > W_STARTED[newest] )); then newest=$i; fi
    [[ "${W_STATE[$i]}" != running ]] || running=$(( running + 1 ))
    [[ "${W_STATE[$i]}" != completed ]] || done=$(( done + 1 ))
    if [[ "${W_ASKING[$i]:-0}" == 1 ]]; then st_ask=$(( st_ask + 1 ))
    elif [[ "${W_VERIFY[$i]:-}" == fail || "${W_VERIFY[$i]:-}" == timeout ]]; then st_vfail=$(( st_vfail + 1 ))
    elif [[ "${W_STATE[$i]}" == failed || "${W_STATE[$i]}" == lost || -n "${W_SCOPE_VIOLATION[$i]:-}" ]]; then st_fail=$(( st_fail + 1 ))
    elif [[ "${W_STATE[$i]}" == running ]]; then st_run=$(( st_run + 1 ))
    elif [[ "${W_MERGE_STATE[$i]:-}" == merged ]]; then st_merged=$(( st_merged + 1 ))
    elif [[ "${W_STATE[$i]}" == completed && -n "${W_WORKTREE[$i]:-}" && "${W_MERGE_STATE[$i]:-}" != discarded ]]; then st_ready=$(( st_ready + 1 ))
    fi
    if [[ "${W_COST_STATUS[$i]:-}" != unknown && "${W_COST[$i]:-}" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
      sum="$(awk -v a="$sum" -v b="${W_COST[$i]}" 'BEGIN {printf "%.4f",a+b}')"; known=$(( known + 1 ))
      [[ "${W_COST_STATUS[$i]}" != estimated ]] || estimated=1
    else unknown=$(( unknown + 1 )); fi
    [[ "${W_ASKING[$i]:-0}" != 1 ]] || waiting_names+="${waiting_names:+, }${W_NAME[$i]}"
    wi=4; worker_next_action "$i"
    case "$REPLY" in answer) wi=0;; fix|resume) wi=1;; merge) wi=2;; wait) wi=3;; esac
    if (( urgent < 0 || wi < rank )); then urgent=$i; rank=$wi; fi
  done
  if (( newest >= 0 )); then
    plan="${W_PLAN_NAME[$newest]:-No plan}"; resolve_plan_file "${W_PLAN_PATH[$newest]:-}"; path="$REPLY"
  fi
  T_ID=(); T_DEPS=(); T_DEPTH=()
  if [[ -n "$path" ]]; then
    parse_plan_tasks "$path"; plan_task_depth
    local sha=''
    if command -v shasum >/dev/null 2>&1; then sha="$(printf '%s' "$path" | shasum -a 256)"; sha="${sha%% *}"; fi
    [[ -z "$sha" || ! -e "$WS_ROOT/.squad/run-plan/$sha.lock" ]] || mode="run-plan"
  fi
  if (( known > 0 )); then cost="\$$sum"; (( estimated == 0 )) || cost+=' est'; (( unknown == 0 )) || cost+=" (+$unknown unknown)"
  else cost='cost unknown'; fi
  running=0; done=0
  for (( j=0; j<${#T_ID[@]}; j++ )); do
    found=-1
    for (( i=0; i<n; i++ )); do
      if [[ "${W_PLAN_NAME[$i]:-}" == "$plan" && "${W_PLAN_TASK[$i]:-${W_NAME[$i]}}" == "${T_ID[$j]}" ]]; then
        if (( found < 0 )) || (( W_STARTED[i] > W_STARTED[found] )); then found=$i; fi
      fi
    done
    if (( found >= 0 )); then
      [[ "${W_STATE[$found]}" != running ]] || running=$(( running + 1 ))
      [[ "${W_STATE[$found]}" != completed ]] || done=$(( done + 1 ))
    fi
  done
  fmt_human_count "${TOTAL_TOKENS:-0}"
  SWARM_STATE_BREAKDOWN="${st_run} run"
  (( st_ask == 0 )) || SWARM_STATE_BREAKDOWN+=" · ${st_ask} ask"
  (( st_fail == 0 )) || SWARM_STATE_BREAKDOWN+=" · ${st_fail} fail"
  (( st_vfail == 0 )) || SWARM_STATE_BREAKDOWN+=" · ${st_vfail} vfail"
  (( st_ready == 0 )) || SWARM_STATE_BREAKDOWN+=" · ${st_ready} ready"
  (( st_merged == 0 )) || SWARM_STATE_BREAKDOWN+=" · ${st_merged} merged"
  if (( ${#T_ID[@]} == 0 )); then
    clamp_line "$plan ▸ $mode · $n workers (${SWARM_STATE_BREAKDOWN}) · $cost · $REPLY tok" "$columns"
  else
    local all_summary=""
    (( n == ${#T_ID[@]} )) || all_summary=" · all $COMPLETED_COUNT/$n done"
    clamp_line "$plan ▸ $mode · tasks $running running / $done done of ${#T_ID[@]}${all_summary} · $cost · $REPLY tok" "$columns"
  fi
  swarm_header="$REPLY"
  for (( i=0; i<${#T_ID[@]}; i++ )); do (( T_DEPTH[i] <= maxdepth )) || maxdepth=${T_DEPTH[$i]}; done
  for (( d=0; d<=maxdepth; d++ )); do
    text=''
    for (( j=0; j<${#T_ID[@]}; j++ )); do
      (( T_DEPTH[j] == d )) || continue
      state='○ ready'; found=-1
      for (( i=0; i<n; i++ )); do
        if [[ "${W_PLAN_NAME[$i]:-}" == "$plan" && "${W_PLAN_TASK[$i]:-${W_NAME[$i]}}" == "${T_ID[$j]}" ]]; then found=$i; fi
      done
      if (( found >= 0 )); then swarm_state "$found"; state="$REPLY"
      else
        for dep in ${T_DEPS[$j]}; do
          blocked=1
          for (( i=0; i<n; i++ )); do
            if [[ "${W_PLAN_TASK[$i]:-${W_NAME[$i]}}" == "$dep" && "${W_PLAN_NAME[$i]:-}" == "$plan" ]]; then
              worker_next_action "$i"; [[ "$REPLY" != "done" ]] || blocked=0
            fi
          done
          if (( blocked )); then state="○ blocked by $dep"; break; fi
        done
      fi
      local node="${T_ID[$j]} $state"
      [[ -z "${T_DEPS[$j]}" ]] || node+=" ◀─ ${T_DEPS[$j]}"
      if [[ -n "$text" ]] && (( ${#text} + ${#node} + 4 > columns - 4 )); then dag+=("$text"); text=''; fi
      text+="${text:+ · }$node"
    done
    [[ -z "$text" ]] || { dag+=("$text"); }
  done
  for (( i=0; i<n; i++ )); do
    found=0
    for dep in ${T_ID[@]+"${T_ID[@]}"}; do [[ "${W_PLAN_TASK[$i]:-${W_NAME[$i]}}" != "$dep" || "${W_PLAN_NAME[$i]:-}" != "$plan" ]] || found=1; done
    if (( found == 0 )); then swarm_state "$i"; other+="${other:+ · }${W_NAME[$i]} $REPLY"; fi
  done
  (( ${#dag[@]} > 0 )) || dag=('No plan tasks available')
  local dagmax=4; (( lines >= 24 )) || dagmax=3
  [[ -z "$other" ]] || dag+=("other: $other")
  if (( ${#dag[@]} > dagmax )); then dag=("${dag[@]:0:$(( dagmax - 1 ))}" "+$(( ${#dag[@]} - dagmax + 1 )) rows${other:+ · other: $other}"); fi
  if [[ -z "$selected_id" && $urgent -ge 0 ]]; then selected_id="${W_NAME[$urgent]}"; fi
  selection_sync
  i=$selected_index
  if (( i >= 0 )); then
    load_report_facts "$i"
    local changed="${REPLY_CHANGED:-No change report}" notes="$REPLY_NOTES" count=0 first='' file gates="${W_GATES[$i]:-}" scope=ok action
    for file in $notes; do count=$(( count + 1 )); done
    text="IN   ${W_TITLE[$i]:-No title}"
    selected_field plan_sha256; local shortsha="${REPLY:0:4}"
    text+=" · plan ${W_PLAN_NAME[$i]:-none} @${shortsha:-????} task ${W_PLAN_TASK[$i]:-${W_NAME[$i]}}"; local input="$text"
    local owned="${W_OWNED[$i]:-}"; owned="${owned//,/ }"; local files=0
    for file in $owned; do [[ -n "$first" ]] || first="$file"; files=$(( files + 1 )); done
    text="owns ${first:-none}"; (( files <= 1 )) || text+=" +$(( files - 1 ))"
    data+=("$input · $text · notes $count injected")
    local run_model="${W_MODEL[$i]:-${W_MODEL_TIER[$i]:-}}"
    trunc_str "$run_model" 18; run_model="$REPLY"
    text="attempt ${W_ATTEMPT[$i]:-1}"
    [[ -z "${W_LOOP_MAX[$i]:-}" ]] || text+=" loop ${W_LOOP_ITER[$i]:-0}/${W_LOOP_MAX[$i]}"
    [[ -z "${W_SANDBOX[$i]:-}" ]] || text+=" ${W_SANDBOX[$i]}"
    local run="RUN  ${W_ENGINE[$i]:-unknown} $run_model $text"
    gates="${gates//:pass/ ✓}"; gates="${gates//:fail/ ✗}"; gates="${gates//:skip/ –}"
    [[ -z "$gates" ]] || run+=" · gates $gates"
    data+=("$run")
    case "${W_SCOPE_VIOLATION[$i]:-}" in ''|0|false|no) ;; *) scope=violation;; esac
    local output="OUT  $changed · scope $scope · verdict ${W_VERDICT[$i]:-unknown}"
    cost='cost unknown'
    if [[ "${W_COST_STATUS[$i]:-unknown}" != unknown && -n "${W_COST[$i]:-}" ]]; then
      text=reported; [[ "${W_COST_STATUS[$i]}" != estimated ]] || text=est
      cost="\$${W_COST[$i]} ($text)"
    fi
    fmt_human_count "${W_TOK[$i]:-0}"; data+=("$output · $cost · $REPLY tokens")
    worker_next_action "$i"; action="$REPLY"
    case "$action" in
      answer) text="answer: squad send … ${W_NAME[$i]}";;
      fix) text="fix round: squad-worker ${W_NAME[$i]} …";;
      resume) text="squad-worker --resume ${W_NAME[$i]}";;
      merge) text="review diff (d), then squad-worker --merge ${W_NAME[$i]}";;
      wait|done) text="$action";; *) text='No action available';;
    esac
    data+=("NEXT $text")
  else data=('IN   No workers yet' 'RUN  Waiting for dispatch' 'OUT  No report yet' 'NEXT wait'); fi
  local nh=${#H_TS[@]} budget start glyph
  budget=$(( lines - 3 ))
  (( columns < 100 )) || budget=$(( ${#data[@]} - 1 ))
  (( budget >= 0 )) || budget=0
  start=$(( nh - budget )); (( start >= 0 )) || start=0
  for (( j=start; j<nh; j++ )); do
    case "${H_TYPE[$j]}" in QUESTION|question) glyph='?';; ANSWER|answer) glyph='↳';; done) glyph='✓';; failed) glyph='✗';; stopped) glyph='■';; *) glyph='▸';; esac
    rfc3339_to_hhmm "${H_TS[$j]}"; text="$REPLY ${H_FROM[$j]}→${H_TO[$j]} $glyph "
    swarm_preview "${H_TYPE[$j]}" "${H_BODY[$j]}"; text+="$REPLY"
    conversation+=("$text")
  done
  (( nh > 0 )) || conversation+=('No messages yet')
  conversation+=("waiting on you: ${waiting_names:-none}")
  return 0
}

build_base_frame_templates() {
  FRAME_TPL=("" "" "" "")
  DIAG_T0=""
  DIAG_T1=""
  DIAG_T2=""
  DIAG_T3=""
  DIAG_LINE_COUNT=0

  local columns lines total_rows
  terminal_columns
  columns="$REPLY"
  terminal_lines
  total_rows="$REPLY"
  lines=$(( total_rows - 2 ))
  if (( xmas_enabled == 1 && details_open == 0 && history_open == 0 && columns >= 24 && total_rows >= 10 )); then
    lines=$(( lines - 1 ))
  fi
  (( lines >= 1 )) || lines=1
  ensure_pad_len "$columns"

  local rule_line="${DASHES_PAD:0:$columns}"
  if (( xmas_enabled == 1 && ascii_glyphs == 0 && columns >= 24 )); then
    local rl="" ri=0
    while (( ri < columns )); do
      if (( ri > 2 && ri < columns - 2 && ri % 18 == 9 )); then
        if (( use_color == 1 )); then
          rl+="${c_xmas_snow}❄${reset}${dim}"
        else
          rl+="❄"
        fi
      else
        rl+="─"
      fi
      ri=$(( ri + 1 ))
    done
    rule_line="${dim}${rl}${reset}"
  elif [[ -n "$dim" ]]; then
    rule_line="${dim}${rule_line}${reset}"
  fi

  if [[ "$layout" == "g2" ]]; then
    build_g2_frame "$columns" "$lines" "$rule_line"
    return 0
  fi

  # Default list layout: Apple-style minimal view
  if [[ "$layout" == "list" ]]; then
    build_list_frame "$columns" "$lines" "$rule_line"
    return 0
  fi

  # Default graph layout: lifecycle flow chart (narrow panes and --root zoom keep the legacy views).
  if [[ "$layout" == "graph" && -z "$zoom_target" ]] && (( columns >= 48 )); then
    build_lifecycle_frame "$columns" "$lines" "$rule_line"
    return 0
  fi

  # 1. Header (2 lines): build from parts and drop least important parts until it fits
  # Order of dropping: key hint -> token total -> since HH:MM -> layout name (-> ws -> title)
  local failed_total=$(( FAILED_COUNT + LOST_COUNT ))
  local run_seg="● ${RUNNING_COUNT} running"
  local done_seg="✓ ${COMPLETED_COUNT} done"
  local fail_seg="✗ ${failed_total} failed"
  local verify_seg=""
  if (( VERIFY_FAIL_COUNT > 0 )); then
    verify_seg="⚠ ${VERIFY_FAIL_COUNT} verify"
  fi
  local counts_plain="${run_seg}  ${done_seg}  ${fail_seg}"
  local counts_disp="$counts_plain"
  if (( use_color == 1 )); then
    counts_disp="${c_running}${run_seg}${reset}  ${c_completed}${done_seg}${reset}  ${c_failed}${fail_seg}${reset}"
  fi
  if [[ -n "$verify_seg" ]]; then
    counts_plain="${counts_plain}  ${verify_seg}"
    if (( use_color == 1 )); then
      counts_disp="${counts_disp}  ${c_failed}${verify_seg}${reset}"
    else
      counts_disp="$counts_plain"
    fi
  fi

  local tok_part=""
  if (( TOTAL_TOKENS > 0 )); then
    fmt_human_count "$TOTAL_TOKENS"
    tok_part="${REPLY} tok"
  fi
  local keys_part=""
  if (( once == 0 )); then
    keys_part="[g]raph [c]ards [t]ree [l]ayout [p]in [v]filter [e]arlier [q]uit"
  fi

  local mgr_hdr_part=""
  if (( all_managers == 1 )); then
    mgr_hdr_part="all managers (${#MANAGERS_LIST[@]})"
  else
    mgr_hdr_part="${MANAGER_ID}"
  fi

  local use_keys=0 use_tok=0 use_since=1 use_layout=1 use_ws=1 use_title=1
  [[ -n "$keys_part" ]] && use_keys=1
  [[ -n "$tok_part" ]] && use_tok=1

  local header_plain=""
  local drop_step=0
  while (( drop_step <= 6 )); do
    header_plain=""
    (( use_title == 1 )) && header_plain="squad orchestration"
    header_plain="${header_plain:+${header_plain} · }${mgr_hdr_part}"
    if (( use_ws == 1 )); then
      header_plain="${header_plain:+${header_plain} · }${WS_NAME}"
    fi
    if (( use_layout == 1 )); then
      header_plain="${header_plain:+${header_plain} · }${layout}"
    fi
    if (( use_since == 1 )); then
      header_plain="${header_plain:+${header_plain} · }since ${SINCE_HHMM}"
    fi
    header_plain="${header_plain:+${header_plain} · }${counts_plain}"
    if (( use_tok == 1 )); then
      header_plain="${header_plain} · ${tok_part}"
    fi
    if (( use_keys == 1 )); then
      header_plain="${header_plain} · ${keys_part}"
    fi

    if (( ${#header_plain} <= columns )); then
      break
    fi

    case "$drop_step" in
      0) use_keys=0 ;;
      1) use_tok=0 ;;
      2) use_since=0 ;;
      3) use_layout=0 ;;
      4) use_ws=0 ;;
      5) use_title=0 ;;
    esac
    drop_step=$(( drop_step + 1 ))
  done

  local header_disp=""
  if (( ${#header_plain} > columns )); then
    # Extreme narrow fallback (e.g. COLUMNS=18): drop trailing count segments before truncating
    local base3_plain="${run_seg}  ${done_seg}  ${fail_seg}"
    if (( ${#base3_plain} <= columns )); then
      header_plain="$base3_plain"
      if (( use_color == 1 )); then
        header_disp="${c_running}${run_seg}${reset}  ${c_completed}${done_seg}${reset}  ${c_failed}${fail_seg}${reset}"
      else
        header_disp="$header_plain"
      fi
    elif (( ${#run_seg} + 2 + ${#done_seg} <= columns )); then
      header_plain="${run_seg}  ${done_seg}"
      if (( use_color == 1 )); then
        header_disp="${c_running}${run_seg}${reset}  ${c_completed}${done_seg}${reset}"
      else
        header_disp="$header_plain"
      fi
    elif (( ${#run_seg} <= columns )); then
      header_plain="$run_seg"
      if (( use_color == 1 )); then
        header_disp="${c_running}${run_seg}${reset}"
      else
        header_disp="$header_plain"
      fi
    else
      header_plain="${run_seg:0:$columns}"
      header_disp="$header_plain"
    fi
  else
    if (( use_title == 1 )); then
      if (( use_color == 1 )); then
        header_disp="${bold}squad orchestration${reset}"
      else
        header_disp="squad orchestration"
      fi
    fi
    header_disp="${header_disp:+${header_disp} · }${mgr_hdr_part}"
    if (( use_ws == 1 )); then
      header_disp="${header_disp:+${header_disp} · }${WS_NAME}"
    fi
    if (( use_layout == 1 )); then
      header_disp="${header_disp:+${header_disp} · }${layout}"
    fi
    if (( use_since == 1 )); then
      header_disp="${header_disp:+${header_disp} · }since ${SINCE_HHMM}"
    fi
    header_disp="${header_disp:+${header_disp} · }${counts_disp}"
    if (( use_tok == 1 )); then
      header_disp="${header_disp} · ${tok_part}"
    fi
    if (( use_keys == 1 )); then
      header_disp="${header_disp} · ${keys_part}"
    fi
  fi

  local top_block="${header_disp}"$'\n'"${rule_line}"$'\n'
  local header_lines=2
  if [[ -n "$zoom_target" ]]; then
    local bc_plain="${MANAGER_ID} › ${zoom_target}"
    trunc_str "$bc_plain" "$columns"
    local bc_disp="$REPLY"
    if (( use_color == 1 && ${#bc_plain} <= columns )); then
      bc_disp="${c_manager}${MANAGER_ID}${reset} › ${bold}${zoom_target}${reset}"
    fi
    top_block+="${bc_disp}"$'\n'
    header_lines=3
  fi

  # 2. Compute budget: header (header_lines) + legend (1) + flow (min(FLOW_LINES=6, hist_cnt) + 2)
  local flow_cfg="${SQUAD_ORCHESTRATION_FLOW_LINES:-6}"
  [[ "$flow_cfg" =~ ^[0-9]+$ ]] || flow_cfg=6
  local hist_cnt="${#H_TS[@]}"
  local want_flow_msgs=0 want_flow_lines=0
  if (( hist_cnt > 0 && flow_cfg > 0 )); then
    want_flow_msgs="$hist_cnt"
    (( want_flow_msgs > flow_cfg )) && want_flow_msgs="$flow_cfg"
    want_flow_lines=$(( want_flow_msgs + 2 ))
  fi

  local diag_budget=$(( lines - (header_lines + 1) - want_flow_lines ))
  (( diag_budget >= 1 )) || diag_budget=1

  # 3. Build diagram
  if (( TOTAL_WORKERS == 0 )); then
    local empty_msg="No worker runs in this session yet."
    (( ${#empty_msg} <= columns )) || empty_msg="${empty_msg:0:$columns}"
    DIAG_T0="${empty_msg}"$'\n'
    DIAG_T1="$DIAG_T0"
    DIAG_T2="$DIAG_T0"
    DIAG_T3="$DIAG_T0"
    DIAG_LINE_COUNT=1
  else
    case "$layout" in
      graph|cards)    build_graph_diagram "$columns" "$diag_budget" ;;
      pipeline) build_pipeline_diagram "$columns" "$diag_budget" ;;
      tree)     build_tree_diagram "$columns" "$diag_budget" ;;
    esac
  fi

  # 4. Flow section: min(SQUAD_ORCHESTRATION_FLOW_LINES=6, what is left after the diagram) + 2
  local flow_block=""
  local rem_after_diag=$(( lines - (header_lines + 1) - DIAG_LINE_COUNT ))
  if (( hist_cnt > 0 && flow_cfg > 0 && rem_after_diag >= 3 )); then
    local max_flow_fit=$(( rem_after_diag - 2 ))
    local flow_limit="$flow_cfg"
    (( flow_limit > max_flow_fit )) && flow_limit="$max_flow_fit"
    local flow_ids=() pinned_ids=() recent_ids=()
    local h_idx=0
    while (( h_idx < hist_cnt )); do
      local visible=0 pinned=0 wi=0
      while (( wi < TOTAL_WORKERS )); do
        if [[ "${H_FROM[$h_idx]}" == "${W_NAME[$wi]}" || "${H_TO[$h_idx]}" == "${W_NAME[$wi]}" ]]; then
          if [[ -z "$zoom_target" || "${W_PARENT[$wi]}" == "$zoom_target" || "${W_NAME[$wi]}" == "$zoom_target" ]]; then
            visible=1
            (( W_ASK_H_IDX[wi] == h_idx )) && pinned=1
          fi
        fi
        wi=$(( wi + 1 ))
      done
      if (( visible == 1 )); then
        local typ="${H_TYPE[$h_idx]}"
        if [[ "$flow_filter" == all || "$flow_filter" == questions && ( "$typ" == QUESTION || "$typ" == ANSWER ) || "$flow_filter" == failures && "$typ" == failed ]]; then
          if (( pinned == 1 )); then
            pinned_ids[${#pinned_ids[@]}]="$h_idx"
          else
            recent_ids[${#recent_ids[@]}]="$h_idx"
          fi
        fi
      fi
      h_idx=$(( h_idx + 1 ))
    done
    flow_ids=( ${pinned_ids[@]+"${pinned_ids[@]}"} )
    local recent_start=$(( ${#recent_ids[@]} - flow_limit + ${#pinned_ids[@]} ))
    (( recent_start >= 0 )) || recent_start=0
    while (( recent_start < ${#recent_ids[@]} )); do
      flow_ids[${#flow_ids[@]}]="${recent_ids[$recent_start]}"
      recent_start=$(( recent_start + 1 ))
    done
    flow_block+="${rule_line}"$'\n'
    trunc_str "Flow (latest ${flow_limit}) · ${flow_filter} [v]filter [e]arlier" "$columns"
    flow_block+="${REPLY}"$'\n'
    local used=0 fi_idx=0
    while (( fi_idx < ${#flow_ids[@]} && used < flow_limit )); do
      h_idx="${flow_ids[$fi_idx]}"
      local f_type="${H_TYPE[$h_idx]}"
      rfc3339_to_hhmm "${H_TS[$h_idx]}"
      local prefix="  ${REPLY}  ${H_FROM[$h_idx]} ──${f_type}──▶ ${H_TO[$h_idx]}  "
      clean_msg_preview "$f_type" "${H_BODY[$h_idx]}"
      local preview="$REPLY" avail=$(( columns - ${#prefix} ))
      if (( avail < 12 )); then
        trunc_str "$prefix" "$columns"
        flow_block+="${REPLY}"$'\n'
        used=$(( used + 1 ))
        prefix="  "
        avail=$(( columns - 2 ))
      fi
      local remaining=$(( flow_limit - used ))
      local pins_left=$(( ${#pinned_ids[@]} - fi_idx - 1 ))
      if (( pins_left > 0 && remaining > pins_left )); then
        remaining=$(( remaining - pins_left ))
      fi
      if (( remaining <= 0 )); then break; fi
      if [[ "$f_type" == QUESTION || "$f_type" == ANSWER ]]; then
        wrap_text "$preview" "$avail" "$remaining"
      else
        trunc_str "$preview" "$avail"
        WRAP_LINES=( "$REPLY" )
      fi
      local li=0 indent="${SPACES_PAD:0:${#prefix}}"
      while (( li < ${#WRAP_LINES[@]} && used < flow_limit )); do
        flow_block+="${prefix}${WRAP_LINES[$li]}"$'\n'
        prefix="$indent"
        used=$(( used + 1 ))
        li=$(( li + 1 ))
      done
      fi_idx=$(( fi_idx + 1 ))
    done
  fi

  # 5. Legend (1 line)
  local legend_plain="Legend: ● running ✓ completed ✗ failed ⏸ stopped ? lost"
  local legend_disp
  if (( AUTO_CLOSE_PINNED == 1 )); then
    legend_disp="pinned · q quit"
    trunc_str "$legend_disp" "$columns"
    legend_disp="${dim}${REPLY}${reset}"
  elif (( AUTO_CLOSE_COUNTING == 1 )); then
    if (( columns >= 80 )); then
      if (( TOTAL_WORKERS == 0 )); then
        legend_disp="Nothing running · closing in ${AUTO_CLOSE_REMAINING}s · p keep open · Enter close now"
      else
        legend_disp="All done · closing in ${AUTO_CLOSE_REMAINING}s · p keep open · Enter close now"
      fi
    else
      legend_disp="closing in ${AUTO_CLOSE_REMAINING}s · p keep · ⏎ close"
    fi
    trunc_str "$legend_disp" "$columns"
    legend_disp="${dim}${REPLY}${reset}"
  elif (( ${#legend_plain} > columns )); then
    legend_disp="${legend_plain:0:$columns}"
  elif (( use_color == 1 )); then
    legend_disp="Legend: ${c_running}● running${reset} ${c_completed}✓ completed${reset} ${c_failed}✗ failed${reset} ${c_stopped}⏸ stopped${reset} ${c_failed}? lost${reset}"
  else
    legend_disp="$legend_plain"
  fi

  FRAME_TPL[0]="${top_block}${DIAG_T0}${flow_block}${legend_disp}"$'\n'
  FRAME_TPL[1]="${top_block}${DIAG_T1}${flow_block}${legend_disp}"$'\n'
  FRAME_TPL[2]="${top_block}${DIAG_T2}${flow_block}${legend_disp}"$'\n'
  FRAME_TPL[3]="${top_block}${DIAG_T3}${flow_block}${legend_disp}"$'\n'
}

# Precompute 16 cached Christmas banner strips (trees, twinkling lights, drifting snow,
# gliding reindeer & Santa sleigh) only when width/theme/color changes — zero per-frame work.
build_xmas_strips() {
  local cols="$1"
  local cache_key="$cols:$use_color:$ascii_glyphs:$xmas_enabled"
  if [[ "$XMAS_CACHE_KEY" == "$cache_key" ]]; then
    return 0
  fi
  XMAS_CACHE_KEY="$cache_key"
  XMAS_STRIP=()
  if (( xmas_enabled == 0 || cols < 24 )); then
    return 0
  fi

  local step left right sky_w sleigh sleigh_w span sleigh_x col h buf
  local light_glyph light_col snow_col star_col
  local lights_u=("★" "✦" "*" "✦")
  local lights_a=("*" "+" "*" "o")

  for (( step = 0; step < 16; step++ )); do
    case $(( step % 4 )) in
      0) light_col="$c_xmas_gold" ;;
      1) light_col="$c_xmas_red" ;;
      2) light_col="$c_xmas_snow" ;;
      *) light_col="$c_xmas_green" ;;
    esac
    snow_col="$c_xmas_snow"
    star_col="$c_xmas_gold"

    if (( ascii_glyphs == 1 )); then
      light_glyph="${lights_a[$(( step % 4 ))]}"
      if (( cols >= 40 )); then
        left="${c_xmas_green}/^\\${reset}${light_col}${light_glyph}${reset} "
        right=" ${light_col}${light_glyph}${reset}${c_xmas_green}/^\\${reset}"
        sky_w=$(( cols - 10 ))
      else
        left="${c_xmas_green}/^\\${reset}"
        right="${c_xmas_green}/^\\${reset}"
        sky_w=$(( cols - 6 ))
      fi
      if (( sky_w >= 12 )); then
        sleigh="${c_xmas_gold}<o<${reset}${c_xmas_red}==:D${reset}"
        sleigh_w=7
      else
        sleigh="${c_xmas_gold}<o${reset}${c_xmas_red}=:D${reset}"
        sleigh_w=5
      fi
    else
      light_glyph="${lights_u[$(( step % 4 ))]}"
      if (( cols >= 44 )); then
        left="🎄${light_col}${light_glyph}${reset}${c_xmas_green}▲${reset} "
        right=" ${c_xmas_green}▲${reset}${light_col}${light_glyph}${reset}🎄"
        sky_w=$(( cols - 10 ))
      else
        left="🎄 "
        right=" 🎄"
        sky_w=$(( cols - 6 ))
      fi
      if (( sky_w >= 14 )); then
        sleigh="🦌🦌🛷🎅"
        sleigh_w=8
      else
        sleigh="🦌🎅"
        sleigh_w=4
      fi
    fi

    span=$(( sky_w - sleigh_w ))
    (( span >= 0 )) || span=0
    if (( span > 0 )); then
      sleigh_x=$(( span - (span * step) / 15 ))
    else
      sleigh_x=0
    fi

    buf=""
    col=0
    while (( col < sky_w )); do
      if (( col == sleigh_x && sky_w >= sleigh_w )); then
        buf+="$sleigh"
        col=$(( col + sleigh_w ))
        continue
      fi
      h=$(( (col * 7 + step * 5) % 19 ))
      if (( h == 0 )); then
        if (( ascii_glyphs == 1 )); then
          buf+="${snow_col}*${reset}"
        else
          buf+="${snow_col}❄${reset}"
        fi
      elif (( h == 7 )); then
        if (( ascii_glyphs == 1 )); then
          buf+="${dim}.${reset}"
        else
          buf+="${dim}·${reset}"
        fi
      elif (( h == 13 )); then
        if (( ascii_glyphs == 1 )); then
          buf+="${star_col}+${reset}"
        else
          buf+="${star_col}✦${reset}"
        fi
      else
        buf+=" "
      fi
      col=$(( col + 1 ))
    done

    XMAS_STRIP[$step]="${left}${buf}${right}"
  done
}

render_cached_frame() {
  local LC_ALL=C
  local fnum="${1:-0}"
  local step=0 spin_idx=0
  if (( use_anim == 1 )); then
    step=$(( fnum % 4 ))
    spin_idx=$(( fnum % ${#SPINNER_GLYPHS[@]} ))
  fi
  local tpl="${FRAME_TPL[$step]}" row_w row_text
  if [[ "$tpl" == *@@XMAS_BANNER@@* ]]; then
    local xmas_idx=0
    if (( use_anim == 1 )) || [[ -n "${SQUAD_ORCHESTRATION_FRAME:-}" ]]; then
      xmas_idx=$(( fnum % 16 ))
    fi
    tpl="${tpl/@@XMAS_BANNER@@/${XMAS_STRIP[$xmas_idx]:-}}"
  fi
  if [[ "$layout" == list && "$tpl" == *@@LIST_ROW_* ]]; then
    for row_w in "${LIST_WORKER_ORDER[@]}"; do
      row_text="${LIST_NORMAL_ROW[$row_w]}"
      if (( use_color == 1 )) && [[ "${W_NAME[$row_w]}" == "$selected_id" ]]; then
        row_text="${LIST_SELECTED_ROW[$row_w]}"
      fi
      tpl="${tpl//@@LIST_ROW_${row_w}@@/$row_text}"
    done
  fi
  local spin="${SPINNER_GLYPHS[$spin_idx]}"
  local ask_c="$c_asking"
  if (( use_anim == 1 && fnum % 2 == 0 )); then
    ask_c="${bold}${c_asking}"
  fi
  if [[ "$tpl" == *@@SPIN@@* ]]; then tpl="${tpl//@@SPIN@@/$spin}"; fi
  if [[ "$tpl" == *@@ASK_CLR@@* ]]; then tpl="${tpl//@@ASK_CLR@@/$ask_c}"; fi
  REPLY="$tpl"
}

# Glyph mapping for ASCII terminals, applied to the finished frame (REPLY).
output_frame() {
  if (( ascii_glyphs == 1 )); then ascii_frame "$1"; else REPLY="$1"; fi
}

# Build a plain-text empty-space mask of the cached frame once per rebuild (every ~2s),
# so 4 FPS top-to-bottom falling snow only lands on empty spaces and never touches text/borders.
build_xmas_snow_mask() {
  local cols="$1" rows="$2"
  XMAS_PLAIN_ROWS=()
  XMAS_ROW_SAFE=()
  XMAS_ROW_DW=()
  XMAS_SNOW_COLS=0
  XMAS_SNOW_ROWS=0
  if (( xmas_enabled == 0 || dumb_term == 1 || details_open == 1 || history_open == 1 || cols < 24 || rows < 10 )); then
    return 0
  fi
  XMAS_SNOW_COLS="$cols"
  XMAS_SNOW_ROWS="$rows"
  local r=1 line plain rest
  while IFS= read -r line || [[ -n "$line" ]]; do
    (( r <= rows )) || break
    if [[ "$line" == *$'\033['* ]]; then
      plain=""
      rest="$line"
      while [[ "$rest" == *$'\033['* ]]; do
        plain+="${rest%%$'\033['*}"
        rest="${rest#*$'\033['}"
        rest="${rest#*m}"
      done
      plain+="$rest"
    else
      plain="$line"
    fi
    XMAS_PLAIN_ROWS[$r]="$plain"
    if [[ "$plain" != *$DW_ODD* ]]; then
      XMAS_ROW_SAFE[$r]=1
      XMAS_ROW_DW[$r]=${#plain}
    else
      XMAS_ROW_SAFE[$r]=0
      display_width "$plain"
      XMAS_ROW_DW[$r]="$DW"
    fi
    r=$(( r + 1 ))
  done <<< "${FRAME_TPL[0]%$'\n'}"
}

# Build O(flakes) cursor-positioned ANSI falling-snow overlay (rows 2..XMAS_SNOW_ROWS).
# Emitted inside synchronized output (?2026h..?2026l) for zero flicker and <0.2% CPU.
build_xmas_snow_overlay() {
  REPLY=""
  if (( xmas_enabled == 0 || dumb_term == 1 || details_open == 1 || history_open == 1 )); then
    return 0
  fi
  local cols="$XMAS_SNOW_COLS" rows="$XMAS_SNOW_ROWS"
  if (( cols < 24 || rows < 10 )); then
    return 0
  fi
  local fnum="${1:-0}"
  (( use_anim == 1 )) || [[ -n "${SQUAD_ORCHESTRATION_FRAME:-}" ]] || fnum=0
  local snow_h=$(( rows - 1 ))
  local n_flakes=$(( cols / 3 ))
  (( n_flakes >= 16 )) || n_flakes=16
  (( n_flakes <= 42 )) || n_flakes=42
  local i row col sway span=$(( cols - 3 )) row_dw p fglyph fcol out=""
  (( span >= 4 )) || return 0
  for (( i = 0; i < n_flakes; i++ )); do
    if (( i % 2 == 0 )); then
      row=$(( 2 + (fnum + i * 7 + (i % 5) * 3) % snow_h ))
    else
      row=$(( 2 + ((fnum / 2) + i * 7 + (i % 5) * 3) % snow_h ))
    fi
    sway=$(( ((row + i) / 3) % 3 - 1 ))
    col=$(( 2 + (i * 17 + 3 + sway + span) % span ))
    row_dw="${XMAS_ROW_DW[$row]:-0}"
    if (( col > row_dw + 1 )); then
      :
    elif (( ${XMAS_ROW_SAFE[$row]:-0} == 1 && col >= 2 && col < row_dw )); then
      p="${XMAS_PLAIN_ROWS[$row]}"
      [[ "${p:$((col - 2)):3}" == "   " ]] || continue
    else
      continue
    fi
    if (( i % 3 == 0 )); then
      fglyph="❄"; (( ascii_glyphs == 1 )) && fglyph="*"
      fcol="$c_xmas_snow"
    elif (( i % 5 == 0 )); then
      fglyph="✦"; (( ascii_glyphs == 1 )) && fglyph="+"
      fcol="$c_xmas_gold"
    else
      fglyph="·"; (( ascii_glyphs == 1 )) && fglyph="."
      fcol="$dim"
    fi
    out+=$'\033['"${row};${col}H${fcol}${fglyph}"
  done
  [[ -z "$out" ]] || out+="$reset"
  REPLY="$out"
}

# Row separators and animation markers are bytes; avoid multibyte pattern scans.
# A dumb terminal gets no escapes: each changed frame is printed after a blank line.
draw_live_frame() {
  local LC_ALL=C frame="$1" snow_overlay="${2:-}" line output="" frame_rows=0 frame_tail=""
  if (( dumb_term == 1 )); then
    [[ "$frame" != "${LAST_DUMB_FRAME:-}" ]] || return 0
    LAST_DUMB_FRAME="$frame"
    printf '\n%s' "$frame"
    [[ "$frame" == *$'\n' ]] || printf '\n'
    return 0
  fi
  frame="${frame%$'\n'}"
  while IFS= read -r line || [[ -n "$line" ]]; do
    (( frame_rows == 0 )) || output+=$'\n'
    output+=$'\033[2K'"$line"
    frame_rows=$(( frame_rows + 1 ))
  done <<< "$frame"
  (( frame_rows >= FRAME_ROWS )) || frame_tail=$'\033['"$(( frame_rows + 1 ))"$';1H\033[J'
  printf '\033[?2026h\033[H%s%s%s\033[?2026l' "$output" "$frame_tail" "$snow_overlay"
}

# Ensure blocking writes on TTY stdout (prevents macOS PTY 1024-byte EAGAIN drops under ttyd/vhs)
if [[ -t 1 ]] && command -v perl >/dev/null 2>&1; then
  perl -MFcntl -e 'fcntl(STDOUT, F_SETFL, fcntl(STDOUT, F_GETFL, 0) & ~O_NONBLOCK)' 2>/dev/null || true
fi

cycle_flow_filter() {
  case "$flow_filter" in
    all) flow_filter=questions ;;
    questions) flow_filter=failures ;;
    failures) flow_filter=all ;;
  esac
}

# Keep selection by ID across reloads; only loaded, scoped workers are eligible.
selected_id=""
selected_index=-1
details_open=0
g2_filter_mode=0
stop_pending=""
action_message=""
keys_hint=""
question_seen=()
questions_initialized=0
notification_start="${SQUAD_ORCHESTRATION_NOW:-$(date +%s)}"
source "$script_dir/lib/squad-notify.sh"
source "$script_dir/lib/squad-panes.sh"

selection_sync() {
  local i rank=5 wi best=-1
  if [[ "$layout" == g2 && -z "$selected_id" ]]; then
    for (( i=0; i<TOTAL_WORKERS; i++ )); do
      worker_next_action "$i"; wi=4
      case "$REPLY" in answer) wi=0;; fix|resume) wi=1;; merge) wi=2;; wait) wi=3;; esac
      if (( wi < rank )); then rank=$wi; best=$i; fi
    done
    (( best < 0 )) || selected_id="${W_NAME[$best]}"
  fi
  selected_index=-1
  for (( i=0; i<TOTAL_WORKERS; i++ )); do
    [[ -z "$zoom_target" || "${W_PARENT[$i]}" == "$zoom_target" || "${W_NAME[$i]}" == "$zoom_target" ]] || continue
    if [[ "${W_NAME[$i]}" == "$selected_id" ]]; then selected_index=$i; return; fi
  done
  for (( i=0; i<TOTAL_WORKERS; i++ )); do
    [[ -z "$zoom_target" || "${W_PARENT[$i]}" == "$zoom_target" || "${W_NAME[$i]}" == "$zoom_target" ]] || continue
    selected_index=$i; selected_id="${W_NAME[$i]}"; return
  done
  selected_id=""
}

notify_questions() {
  local i key seen old
  for (( i=0; i<${#H_TS[@]}; i++ )); do
    [[ "${H_TYPE[$i]}" == QUESTION ]] || continue
    key="${H_TS[$i]}|${H_FROM[$i]}|${H_TO[$i]}|${H_BODY[$i]}"
    seen=0
    for old in ${question_seen[@]+"${question_seen[@]}"}; do
      [[ "$old" != "$key" ]] || seen=1
    done
    if (( seen == 0 )); then
      question_seen[${#question_seen[@]}]="$key"
      rfc3339_to_epoch "${H_TS[$i]}"
      if (( questions_initialized == 1 && once == 0 && REPLY >= notification_start )); then
        squad_notify "Question from ${H_FROM[$i]}" "${H_BODY[$i]}" || true
      fi
    fi
  done
  questions_initialized=1
}

selected_field() {
  REPLY=""
  local line
  [[ $selected_index -ge 0 ]] || return 0
  [[ -f "${W_STATUS_FILE[$selected_index]}" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "${line%%=*}" != "$1" ]] || REPLY="${line#*=}"
  done <"${W_STATUS_FILE[$selected_index]}"
}

# A pager is an executable name, never a shell expression; strip terminal controls.
page_selected() {
  local kind="$1" path output base
  output="$(mktemp "${TMPDIR:-/tmp}/squad-panel.XXXXXXXX")" || return 1
  if [[ "$kind" == d ]]; then
    path="${W_WORKTREE[$selected_index]}"
    selected_field base; base="$REPLY"
    [[ "$base" =~ ^[0-9a-fA-F]{7,40}$ ]] || base=HEAD
    if [[ ! -d "$path" ]] || ! git -C "$path" diff --no-ext-diff --no-textconv "$base" -- >"$output" 2>/dev/null; then
      action_message="Diff unavailable"; rm -f "$output"; return 0
    fi
  else
    selected_field report; path="$REPLY"
    if [[ ! -f "$path" ]]; then action_message="Report unavailable"; rm -f "$output"; return 0; fi
    cat -- "$path" >"$output"
  fi
  [[ -z "$saved_tty" ]] || stty "$saved_tty" 2>/dev/null || true
  LC_ALL=C tr -d '\000-\010\013-\037\177' <"$output" | "${PAGER:-less}" || action_message="Pager failed"
  rm -f "$output"
  [[ -z "$saved_tty" ]] || stty -icanon -echo 2>/dev/null || true
}

panel_key() {
  local key="$1" i step command_script
  selection_sync
  if [[ -n "$stop_pending" ]]; then
    if [[ "$key" == y ]]; then
      if [[ "$stop_pending" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ && "$stop_pending" != all ]]; then
        if (cd "$WS_ROOT" && "$script_dir/squad-worker.sh" --stop "$stop_pending") >/dev/null 2>&1; then
          action_message="Stop requested: $stop_pending"
        else action_message="Stop failed: $stop_pending"; fi
      else action_message="Invalid worker ID"; fi
    else action_message="Stop cancelled"; fi
    stop_pending=""
    return 0
  fi
  case "$key" in
    j|k)
      step=1; [[ "$key" != k ]] || step=-1
      if [[ "$layout" == "list" && ${#LIST_WORKER_ORDER[@]} -gt 0 ]]; then
        local cur_pos=-1 oi
        for (( oi=0; oi<${#LIST_WORKER_ORDER[@]}; oi++ )); do
          i=${LIST_WORKER_ORDER[$oi]:--1}
          (( i >= 0 && i < TOTAL_WORKERS )) || continue
          if [[ "${W_NAME[$i]:-}" == "$selected_id" ]]; then
            cur_pos=$oi; break
          fi
        done
        local new_pos=$(( cur_pos + step ))
        if (( new_pos < 0 )); then new_pos=0; fi
        if (( new_pos >= ${#LIST_WORKER_ORDER[@]} )); then new_pos=$(( ${#LIST_WORKER_ORDER[@]} - 1 )); fi
        i=${LIST_WORKER_ORDER[$new_pos]:--1}
        if (( i >= 0 && i < TOTAL_WORKERS )) && [[ -n "${W_NAME[$i]:-}" ]]; then
          selected_id="${W_NAME[$i]}"
        fi
      else
        i=$(( selected_index + step ))
        if [[ "$layout" == g2 ]] && (( TOTAL_WORKERS > 0 )); then i=$(( (i + TOTAL_WORKERS) % TOTAL_WORKERS )); fi
        while (( i >= 0 && i < TOTAL_WORKERS )); do
          if [[ -z "$zoom_target" || "${W_PARENT[$i]}" == "$zoom_target" || "${W_NAME[$i]}" == "$zoom_target" ]]; then
            selected_id="${W_NAME[$i]}"; break
          fi
          i=$(( i + step ))
        done
      fi
      ;;
    i) details_open=$(( 1 - details_open )) ;;
    f) [[ "$layout" == g2 ]] || return 1; if (( g2_filter_mode == 1 )); then g2_filter_mode=0; else g2_filter_mode=1; fi ;;
    F) [[ "$layout" == g2 ]] || return 1; g2_filter_mode=$(( (g2_filter_mode + 1) % 5 )) ;;
    h)
      if [[ "$layout" == "list" ]]; then
        history_open=$(( 1 - history_open ))
      else
        history_expanded=$(( 1 - history_expanded ))
      fi
      ;;
    esc)
      if (( details_open == 1 )); then details_open=0
g2_filter_mode=0
      elif (( history_open == 1 )); then history_open=0
      elif (( g2_filter_mode != 0 )); then g2_filter_mode=0
      elif [[ -z "$locked_root" ]]; then zoom_target=""; fi
      ;;
    d|r|s|m)
      (( selected_index >= 0 )) || return 0
      if (( once == 1 )); then action_message="Actions disabled in --once"; return 0; fi
      case "$key" in
        d|r) page_selected "$key" ;;
        s) stop_pending="$selected_id" ;;
        m)
          command_script="$(mktemp "$workers_dir/.panel-monitor.XXXXXXXX")" || return 0
          {
            printf '#!/bin/bash\nexport SQUAD_ORCA_CLOSE_ON_EXIT=1\n'
            [[ -z "${SQUAD_DEVKIT_ORCA_TERMINAL:-}" ]] || printf 'export SQUAD_DEVKIT_ORCA_TERMINAL=%q\n' "$SQUAD_DEVKIT_ORCA_TERMINAL"
            [[ -z "${ORCA_CLI_COMMAND:-}" ]] || printf 'export ORCA_CLI_COMMAND=%q\n' "$ORCA_CLI_COMMAND"
            [[ -z "${SQUAD_ORCA_CLOSE_SYNC:-}" ]] || printf 'export SQUAD_ORCA_CLOSE_SYNC=%q\n' "$SQUAD_ORCA_CLOSE_SYNC"
            printf 'exec %q %q\n' "$script_dir/squad-worker-monitor.sh" "${W_STATUS_FILE[$selected_index]}"
          } >"$command_script"
          chmod +x "$command_script"
          if squad_open_monitor "$command_script" "$selected_id monitor" "$WS_ROOT" "$workers_dir" "$command_script" required >/dev/null 2>&1; then
            action_message="Monitor opened: $selected_id"
          else action_message="Monitor split failed"; rm -f "$command_script"; fi
          ;;
      esac
      ;;
    *) return 1 ;;
  esac
  idle_start_sec=$SECONDS
  AUTO_CLOSE_PINNED="${is_pinned:-0}"
  return 0
}

# Fit every frame template to the pane, so a wide or tall line can never wrap or scroll
# the screen and make the next redraw land on a shifted frame.
FRAME_ROWS=24
clamp_frame_templates() {
  local columns="$1" rows n preclamped
  terminal_lines; rows="$REPLY"
  FRAME_ROWS="$rows"
  for n in 0 1 2 3; do
    if (( n > 0 )) && [[ "${FRAME_TPL[$n]}" == "${FRAME_TPL[$(( n - 1 ))]}" ]]; then
      FRAME_TPL[$n]="${FRAME_TPL[$(( n - 1 ))]}"
      continue
    fi
    preclamped="${BASE_FRAME_ROWS[$n]:-0}"
    if (( details_open == 1 || history_open == 1 )); then preclamped=0; fi
    clamp_frame "${FRAME_TPL[$n]}" "$columns" "$rows" "$preclamped"
    FRAME_TPL[$n]="$REPLY"
  done
}

build_frame_templates() {
  selection_sync
  notify_questions
  terminal_columns; local cache_columns="$REPLY"
  terminal_lines; local cache_lines="$REPLY"
  local render_key="$layout:$cache_columns:$cache_lines:$zoom_target:$focus:$history_expanded:$flow_filter:$expand_earlier:$xmas_enabled:$AUTO_CLOSE_PINNED:$AUTO_CLOSE_COUNTING:$AUTO_CLOSE_REMAINING"
  [[ "$layout" != g2 ]] || render_key+=":$selected_id:$g2_filter_mode"
  if (( details_open == 0 && history_open == 0 )); then
    if [[ "${base_render_key:-}" != "$render_key" ]]; then base_frame_valid=0; fi
    base_render_key="$render_key"
  fi
  if (( history_open == 1 )); then
    terminal_columns; local columns="$REPLY"
    ensure_pad_len "$columns"
    local rule_line="${DASHES_PAD:0:$columns}"
    if [[ -n "$dim" ]]; then
      rule_line="${dim}${rule_line}${reset}"
    fi
    build_history_screen "$columns" "$rule_line"
    clamp_frame_templates "$columns"
    return 0
  fi
  if (( details_open == 0 )); then
    if (( base_frame_valid == 0 )); then
      build_base_frame_templates
      # Keep hidden rows for the overflow count; only visible rows need width work.
      local base_n base_text
      for base_n in 0 1 2 3; do
        if (( base_n > 0 )) && [[ "${FRAME_TPL[$base_n]}" == "$base_text" ]]; then
          FRAME_TPL[$base_n]="${FRAME_TPL[$((base_n-1))]}"
          BASE_FRAME_ROWS[$base_n]="${BASE_FRAME_ROWS[$((base_n-1))]}"
          continue
        fi
        base_text="${FRAME_TPL[$base_n]}"
        clamp_frame "$base_text" "$cache_columns" 2147483647 0 "$cache_lines"
        FRAME_TPL[$base_n]="$REPLY"
        BASE_FRAME_ROWS[$base_n]="$CLAMP_ROWS"
        (( BASE_FRAME_ROWS[base_n] <= cache_lines )) || BASE_FRAME_ROWS[$base_n]="$cache_lines"
      done
      BASE_FRAME_TPL=("${FRAME_TPL[@]}")
      base_frame_valid=1
    else
      FRAME_TPL=("${BASE_FRAME_TPL[@]}")
    fi
  fi
  local columns footer text key n detail_budget detail_height
  terminal_columns; columns="$REPLY"
  footer=""
  if [[ "$layout" != "list" ]]; then
    text="> ${selected_id:-no worker} · j/k select · i details"
    if [[ "$layout" == g2 ]] && (( selected_index >= 0 )) &&
        [[ "${W_STATE[$selected_index]:-}" == running ]]; then
      local activity="${W_ACTIVITY[$selected_index]:-${W_TITLE[$selected_index]:-}}"
      fmt_elapsed_short "${W_ELAPSED[$selected_index]}"
      local elapsed="$REPLY"
      fmt_human_count "${W_TOK[$selected_index]:-0}"
      text="> $selected_id · $REPLY tok"
      if (( columns >= 80 )); then text+=" · elapsed $elapsed"; fi
      text+="${activity:+ · $activity}"
      if [[ -n "${W_OUT_AGE[$selected_index]:-}" ]]; then
        fmt_elapsed_short "${W_OUT_AGE[$selected_index]}"
        text+=" · output $REPLY ago"
      fi
    fi
    text="${text//[[:cntrl:]]/}"
    trunc_str "$text" "$columns"; footer+="$REPLY"$'\n'
  fi
  if (( details_open == 1 && selected_index >= 0 )); then
    footer=""
    terminal_lines; detail_height="$REPLY"; detail_budget=$(( detail_height - 1 ))
    [[ -z "$stop_pending" && -z "$action_message" ]] || detail_budget=$(( detail_budget - 1 ))
    for key in worker model model_tier attempt tier_override plan worktree log report verify verify_exit merged discarded scope_violation; do
      (( detail_budget > 0 )) || break
      selected_field "$key"
      text="$key: ${REPLY:-—}"
      text="${text//[[:cntrl:]]/}"
      trunc_str "$text" "$columns"; footer+="$REPLY"$'\n'
      detail_budget=$(( detail_budget - 1 ))
    done
    if (( detail_budget > 0 )); then
      text="round: ${W_ROUND[$selected_index]} ${W_ROUND_REASON[$selected_index]:-} · merge: ${W_MERGE_STATE[$selected_index]:-—}"
      trunc_str "$text" "$columns"; footer+="$REPLY"$'\n'
      detail_budget=$(( detail_budget - 1 ))
    fi
    if (( detail_budget > 0 )); then
      text="activity: ${W_ACTIVITY[$selected_index]:-—} · tokens: ${W_TOK[$selected_index]:-0}"
      text="${text//[[:cntrl:]]/}"
      trunc_str "$text" "$columns"; footer+="$REPLY"$'\n'
    fi
    if (( detail_height > 1 )) || [[ -z "$stop_pending" && -z "$action_message" ]]; then
      text="d diff · r report · s stop · m monitor · Esc back"
      trunc_str "$text" "$columns"; footer+="$REPLY"$'\n'
    fi
    FRAME_TPL=("" "" "" "")
  fi
  text="$action_message"
  [[ -z "$stop_pending" ]] || text="Stop $stop_pending? y/n"
  if [[ -n "$text" ]]; then trunc_str "$text" "$columns"; footer+="$REPLY"$'\n'; fi
  if [[ -n "$keys_hint" ]]; then trunc_str "$keys_hint" "$columns"; footer+="${dim}${REPLY}${reset}"$'\n'; fi
  local xmas_prefix=""
  if (( xmas_enabled == 1 && details_open == 0 && history_open == 0 && columns >= 24 && cache_lines >= 10 )); then
    build_xmas_strips "$columns"
    xmas_prefix="@@XMAS_BANNER@@"$'\n'
  fi
  for n in 0 1 2 3; do FRAME_TPL[$n]="${xmas_prefix}${FRAME_TPL[$n]}${footer}"; done
  clamp_frame_templates "$columns"
  build_xmas_snow_mask "$columns" "$FRAME_ROWS"
}

# One-shot execution mode
if [[ "${SQUAD_ORCHESTRATION_TEST_SOURCE:-0}" == 1 ]]; then return 0; fi

if (( once == 1 )) || { [[ ! -t 1 ]] && [[ "${SQUAD_ORCHESTRATION_LIVE:-0}" != 1 ]]; }; then
  load_data
  build_frame_templates
  forced_frame="${SQUAD_ORCHESTRATION_FRAME:-0}"
  [[ "$forced_frame" =~ ^[0-9]+$ ]] || forced_frame=0
  render_cached_frame "$forced_frame"
  if [[ -n "${SQUAD_ORCHESTRATION_SWITCH_LAYOUT:-}" ]]; then
    for next_step in ${SQUAD_ORCHESTRATION_SWITCH_LAYOUT//,/ }; do
      case "$next_step" in
        list|graph|g2|cards|pipeline|tree)
          layout="$next_step"
          ;;
        w|W) layout="g2" ;;
        v|filter) cycle_flow_filter ;;
        e|expand) expand_earlier=$(( 1 - expand_earlier )) ;;
        zoom:*)
          zoom_target="${next_step#zoom:}"
          ;;
        unzoom)
          zoom_target=""
          ;;
      esac
      panel_key "$next_step" || true
      build_frame_templates
      render_cached_frame "$forced_frame"
    done
  fi
  output_frame "$REPLY"
  printf '%s' "$REPLY"
  if [[ "${SQUAD_ORCHESTRATION_REEXEC:-0}" != 1 && -n "${SQUAD_WORKER_MONITOR_READY:-}" ]]; then
    printf '%s\n' "$$" >"$SQUAD_WORKER_MONITOR_READY"
  fi
  exit 0
fi

squad_panes_lock() {
  local lock="$1/${2:-.pane.lock}"
  for _ in $(seq 1 40); do
    mkdir "$lock" 2>/dev/null && return 0
    sleep 0.25
  done
  return 1
}

squad_panes_unlock() {
  rmdir "$1/${2:-.pane.lock}" 2>/dev/null || true
}

holding_orchestration_lock=0
try_auto_close() {
  if ! squad_panes_lock "$workers_dir" .orchestration.lock; then
    idle_start_sec=$SECONDS
    return 1
  fi
  holding_orchestration_lock=1

  load_data

  local cancel_close=0
  if (( RUNNING_COUNT > 0 )); then
    cancel_close=1
  else
    local check_now="${SQUAD_ORCHESTRATION_NOW:-$(date +%s)}"
    local wi=0
    while (( wi < TOTAL_WORKERS )); do
      local st="${W_STARTED[$wi]}"
      if [[ -n "$st" && "$st" =~ ^[0-9]+$ ]] && (( st >= check_now - 10 )); then
        cancel_close=1
        break
      fi
      wi=$(( wi + 1 ))
    done
  fi

  if (( cancel_close == 1 )); then
    if (( RUNNING_COUNT > 0 )); then
      idle_start_sec=0
      AUTO_CLOSE_COUNTING=0
      AUTO_CLOSE_REMAINING=0
    else
      idle_start_sec=$SECONDS
    fi
    squad_panes_unlock "$workers_dir" .orchestration.lock
    holding_orchestration_lock=0
    build_frame_templates
    subframe=0
    return 1
  fi

  local mf
  for mf in "$workers_dir"/.orchestration-*.pid; do
    if [[ -f "$mf" ]]; then
      local mpid=""
      IFS= read -r mpid <"$mf" || true
      mpid="${mpid//[[:space:]]/}"
      if [[ "$mpid" == "$$" ]]; then
        rm -f "$mf"
      fi
    fi
  done

  squad_panes_unlock "$workers_dir" .orchestration.lock
  holding_orchestration_lock=0

  [[ -z "$saved_tty" ]] || stty "$saved_tty" 2>/dev/null || true

  if [[ -t 1 ]] && (( dumb_term == 0 )); then
    printf '\033[?2026l\033[?25h\033[0m\033[H\033[2J'
    clear 2>/dev/null || true
  fi

  exit 0
}

cleanup_live_session() {
  if (( holding_orchestration_lock == 1 )); then
    squad_panes_unlock "$workers_dir" .orchestration.lock
    holding_orchestration_lock=0
  fi
  [[ -z "$saved_tty" ]] || stty "$saved_tty" 2>/dev/null || true
  if (( reloading_on_hup == 0 && once == 0 && orca_self_closed == 0 )); then
    orca_self_closed=1
    if declare -F squad_panes_orca_close_self >/dev/null 2>&1; then
      squad_panes_orca_close_self
    fi
  fi
}

# Interactive loop with two clocks:
# - Data reload every SQUAD_ORCHESTRATION_INTERVAL (default 2s)
# - Animation redraw at SQUAD_ORCHESTRATION_FPS (default 4 FPS) from cached templates
interval="${SQUAD_ORCHESTRATION_INTERVAL:-2}"
[[ "$interval" =~ ^[0-9]+$ ]] && (( interval >= 1 )) || interval=2

fps="${SQUAD_ORCHESTRATION_FPS:-4}"
[[ "$fps" =~ ^[0-9]+$ ]] && (( fps >= 1 )) || fps=4

if (( fps == 1 )); then
  frame_delay="1"
else
  printf -v frame_delay '0.%03d' $(( 1000 / fps ))
fi

frames_per_reload=$(( interval * fps ))
(( frames_per_reload >= 1 )) || frames_per_reload=1

auto_close_hold=""
if [[ -n "${SQUAD_ORCHESTRATION_HOLD:-}" ]]; then
  if [[ "$SQUAD_ORCHESTRATION_HOLD" =~ ^[0-9]+$ ]]; then
    auto_close_hold="$SQUAD_ORCHESTRATION_HOLD"
  else
    auto_close_hold=60
  fi
elif [[ -n "${SQUAD_WORKER_PANE_HOLD:-}" ]]; then
  if [[ "$SQUAD_WORKER_PANE_HOLD" =~ ^[0-9]+$ ]]; then
    auto_close_hold="$SQUAD_WORKER_PANE_HOLD"
  else
    auto_close_hold=60
  fi
else
  auto_close_hold=60
fi

idle_start_sec=0
is_pinned=0
need_template_rebuild=0

saved_tty=""
trap 'ORCH_COLUMNS=""; ORCH_LINES=""; base_frame_valid=0; need_template_rebuild=1' WINCH
trap 'cleanup_live_session' EXIT
trap 'cleanup_live_session; trap - INT; kill -INT "$$"' INT
trap 'cleanup_live_session; trap - TERM; kill -TERM "$$"' TERM
if [[ -t 0 ]] && (( BASH_VERSINFO[0] < 4 )) && [[ "$frame_delay" == *.* ]]; then
  saved_tty="$(stty -g 2>/dev/null || true)"
  if [[ -n "$saved_tty" ]]; then
    stty -icanon -echo 2>/dev/null || true
  fi
  # Bash 3.2 has no sub-second `read -t`; keys use perl's select, so without perl the view is read-only.
  command -v perl >/dev/null 2>&1 || keys_hint="keys need bash 4+ or perl"
fi

first_frame=1
frame_counter=0
subframe=0
need_reload=1

while true; do
  if [[ -n "${SQUAD_DEVKIT_MANAGER_WRAPPER_PID:-}" ]] && ! squad_monitor_pid_alive "${SQUAD_DEVKIT_MANAGER_WRAPPER_WINPID:-$SQUAD_DEVKIT_MANAGER_WRAPPER_PID}"; then
    exit 0
  fi

  if (( need_reload == 1 || subframe >= frames_per_reload )); then
    load_data
    need_reload=0
    subframe=0
    need_template_rebuild=1
  fi

  if (( RUNNING_COUNT == 0 )); then
    if (( is_pinned == 1 || details_open == 1 )); then
      if (( AUTO_CLOSE_PINNED != 1 || AUTO_CLOSE_COUNTING != 0 )); then
        AUTO_CLOSE_PINNED=1
        AUTO_CLOSE_COUNTING=0
        AUTO_CLOSE_REMAINING=0
        need_template_rebuild=1
      fi
    elif (( auto_close_hold > 0 )); then
      if (( idle_start_sec == 0 )); then
        idle_start_sec=$SECONDS
      fi
      rem=$(( auto_close_hold - (SECONDS - idle_start_sec) ))
      (( rem < 0 )) && rem=0
      if (( AUTO_CLOSE_COUNTING != 1 || AUTO_CLOSE_REMAINING != rem )); then
        AUTO_CLOSE_COUNTING=1
        AUTO_CLOSE_REMAINING="$rem"
        need_template_rebuild=1
      fi
      if (( rem <= 0 )); then
        try_auto_close
      fi
    else
      if (( AUTO_CLOSE_COUNTING != 0 )); then
        AUTO_CLOSE_COUNTING=0
        AUTO_CLOSE_REMAINING=0
        need_template_rebuild=1
      fi
    fi
  else
    idle_start_sec=0
    if (( AUTO_CLOSE_COUNTING != 0 )); then
      AUTO_CLOSE_COUNTING=0
      AUTO_CLOSE_REMAINING=0
      need_template_rebuild=1
    fi
    if (( is_pinned == 1 && AUTO_CLOSE_PINNED != 1 )); then
      AUTO_CLOSE_PINNED=1
      need_template_rebuild=1
    fi
  fi

  terminal_columns; current_columns="$REPLY"
  terminal_lines; current_lines="$REPLY"
  if [[ "${last_dimensions:-}" != "$current_columns:$current_lines" ]]; then
    last_dimensions="$current_columns:$current_lines"
    base_frame_valid=0
    need_template_rebuild=1
  fi
  if (( need_template_rebuild == 1 )); then
    build_frame_templates
    need_template_rebuild=0
  fi

  draw_fnum="${SQUAD_ORCHESTRATION_FRAME:-$frame_counter}"
  [[ "$draw_fnum" =~ ^[0-9]+$ ]] || draw_fnum="$frame_counter"
  render_cached_frame "$draw_fnum"
  output_frame "$REPLY"
  live_frame_out="$REPLY"
  build_xmas_snow_overlay "$draw_fnum"
  draw_live_frame "$live_frame_out" "$REPLY"

  if (( first_frame == 1 )); then
    first_frame=0
    if [[ "${SQUAD_ORCHESTRATION_REEXEC:-0}" != 1 && -n "${SQUAD_WORKER_MONITOR_READY:-}" ]]; then
      printf '%s\n' "$$" >"$SQUAD_WORKER_MONITOR_READY"
    fi
  fi

  if [[ -t 0 ]]; then
    key=""
    key_pressed=0
    if (( BASH_VERSINFO[0] >= 4 )) || [[ "$frame_delay" != *.* ]]; then
      if IFS= read -r -s -t "$frame_delay" -n 1 key 2>/dev/null; then
        key_pressed=1
      fi
    elif command -v perl >/dev/null 2>&1; then
      key="$(perl -e 'vec($r="",0,1)=1; if(select($r,undef,undef,$ARGV[0])>0){sysread(STDIN,$c,1);print $c}else{exit 2}' "$frame_delay" 2>/dev/null)" && key_pressed=1
    else
      sleep "$frame_delay"
    fi
    while (( key_pressed == 1 )); do
      if [[ "$key" == $'\033' ]]; then
        arrow=""
        if (( BASH_VERSINFO[0] >= 4 )); then
          IFS= read -r -s -t 0.05 -n 2 arrow 2>/dev/null || true
        elif command -v perl >/dev/null 2>&1; then
          arrow="$(perl -e 'vec($r="",0,1)=1; if(select($r,undef,undef,0.05)>0){sysread(STDIN,$c,2);print $c}' 2>/dev/null)"
        fi
        case "$arrow" in '[A') key=k ;; '[B') key=j ;; *) key=esc ;; esac
      fi
      case "$key" in
        j|k|i|d|r|s|m)
          # Buffered layout/zoom changes must refresh list indices before navigation.
          if (( need_template_rebuild == 1 )); then
            build_frame_templates
            need_template_rebuild=0
          fi
          ;;
      esac
      if panel_key "$key"; then
        need_template_rebuild=1
        subframe=0
      else
      case "$key" in
        q|Q)
          exit 0
          ;;
        p|P)
          is_pinned=1
          AUTO_CLOSE_PINNED=1
          AUTO_CLOSE_COUNTING=0
          idle_start_sec=0
          need_template_rebuild=1
          subframe=0
          ;;
        ""|$'\n'|$'\r')
          if (( AUTO_CLOSE_COUNTING == 1 )); then
            try_auto_close
          fi
          ;;
        w|W)
          layout="g2"
          need_template_rebuild=1
          subframe=0
          ;;
        g|G)
          layout="graph"
          need_template_rebuild=1
          subframe=0
          ;;
        t|T)
          layout="tree"
          need_template_rebuild=1
          subframe=0
          ;;
        a|A)
          all_managers=$(( 1 - all_managers ))
          load_data
          need_template_rebuild=1
          subframe=0
          ;;
        [1-9])
          if (( key <= ${#SM_LIST[@]} )); then
            zoom_target="${W_NAME[${SM_LIST[$(( key - 1 ))]}]}"
            need_template_rebuild=1
            subframe=0
          fi
          ;;
        z|Z)
          if (( ${#SM_LIST[@]} > 0 )); then
            next_sm_pos=0
            if [[ -n "$zoom_target" ]]; then
              sm_i=0
              while (( sm_i < ${#SM_LIST[@]} )); do
                if [[ "${W_NAME[${SM_LIST[$sm_i]}]}" == "$zoom_target" ]]; then
                  next_sm_pos=$(( (sm_i + 1) % ${#SM_LIST[@]} ))
                  break
                fi
                sm_i=$(( sm_i + 1 ))
              done
            fi
            zoom_target="${W_NAME[${SM_LIST[$next_sm_pos]}]}"
            need_template_rebuild=1
            subframe=0
          fi
          ;;
        $'\033'|$'\177'|$'\010'|$'\b')
          if [[ -z "$locked_root" && -n "$zoom_target" ]]; then
            zoom_target=""
            need_template_rebuild=1
            subframe=0
          fi
          ;;
        c|C)
          layout="cards"
          need_template_rebuild=1
          subframe=0
          ;;
        o|O)
          case "$layout" in
            list)     layout="graph" ;;
            graph)    layout="g2" ;;
            g2)       layout="cards" ;;
            cards)    layout="pipeline" ;;
            pipeline) layout="tree" ;;
            *)        layout="list" ;;
          esac
          need_template_rebuild=1
          subframe=0
          ;;
        v|V)
          cycle_flow_filter
          need_template_rebuild=1
          subframe=0
          ;;
        e|E)
          expand_earlier=$(( 1 - expand_earlier ))
          need_template_rebuild=1
          subframe=0
          ;;
        x|X)
          xmas_enabled=$(( 1 - xmas_enabled ))
          XMAS_CACHE_KEY=""
          base_frame_valid=0
          need_template_rebuild=1
          subframe=0
          ;;
        f|F)
          focus=$(( 1 - focus ))
          need_template_rebuild=1
          subframe=0
          ;;
        h|H)
          if [[ "$layout" == "list" ]]; then
            history_open=$(( 1 - history_open ))
          else
            history_expanded=$(( 1 - history_expanded ))
          fi
          need_template_rebuild=1
          subframe=0
          ;;
        $'\t'|l|L)
          case "$layout" in
            list)     layout="graph" ;;
            graph)    layout="g2" ;;
            g2)       layout="cards" ;;
            cards)    layout="tree" ;;
            pipeline) layout="tree" ;;
            tree)     layout="list" ;;
            *)        layout="list" ;;
          esac
          need_template_rebuild=1
          subframe=0
          ;;
      esac
      fi
      key=""
      key_pressed=0
      if (( BASH_VERSINFO[0] >= 4 )); then
        IFS= read -r -s -t 0 -n 1 key 2>/dev/null && IFS= read -r -s -t 0.001 -n 1 key 2>/dev/null && key_pressed=1
      elif command -v perl >/dev/null 2>&1; then
        key="$(perl -e 'vec($r="",0,1)=1; if(select($r,undef,undef,0)>0){sysread(STDIN,$c,1);print $c}else{exit 2}' 2>/dev/null)" && key_pressed=1
      fi
    done
  else
    sleep "$frame_delay"
  fi

  frame_counter=$(( frame_counter + 1 ))
  subframe=$(( subframe + 1 ))
done
