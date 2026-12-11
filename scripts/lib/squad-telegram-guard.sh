#!/usr/bin/env bash
# Claude Code PreToolUse guard for Telegram-reachable sessions.
# Reads hook JSON on stdin. Prints a deny JSON object and exits 0 when the
# tool call is blocked; prints nothing and exits 0 when allowed.
# Fail closed: invalid JSON or jq failure blocks the call.
# Never logs or echoes the tool command text.
set -euo pipefail

_tg_guard_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=squad-jq.sh
source "$_tg_guard_lib_dir/squad-jq.sh"

# Print the deny payload and exit successfully so Claude treats it as a block.
_tg_guard_deny() {
  local reason="$1"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Blocked by the Telegram remote guard: %s. Run it yourself at the laptop if it is really needed."}}\n' "$reason"
  exit 0
}

# Print nothing, exit successfully.
_tg_guard_allow() {
  exit 0
}

_tg_guard_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Same resolution as tg_config_file in squad-telegram-spool.sh, kept local to
# avoid sourcing a lib with side effects.
_tg_guard_config_file() {
  printf '%s\n' "${SQUAD_DEVKIT_TELEGRAM_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/squad-devkit/telegram.env}"
}

# True only for an exact TELEGRAM_GUARD=0 assignment (optional export, optional
# quotes, trailing spaces). The file is parsed, never sourced.
_tg_guard_disabled() {
  local file line
  file="$(_tg_guard_config_file)"
  [[ -f "$file" && -r "$file" ]] || return 1
  line="$(sed -nE 's/^(export[[:space:]]+)?TELEGRAM_GUARD=//p' "$file" 2>/dev/null | tail -n 1 | tr -d "\"'" | sed -E 's/[[:space:]]+$//')" || line=""
  [[ "$line" == 0 ]]
}

# Resolve a path against a cwd and collapse . and .. lexically (no FS access).
_tg_guard_normalize_path() {
  local path="$1" cwd="${2:-$PWD}"
  local comp
  if [[ "$path" != /* ]]; then
    path="$cwd/$path"
  fi
  # Collapse repeated slashes.
  while [[ "$path" == *//* ]]; do
    path="${path//\/\///}"
  done
  local parts=()
  while IFS='' read -r -d '/' comp; do
    [[ -n "$comp" ]] || continue
    [[ "$comp" != "." ]] || continue
    if [[ "$comp" == ".." ]]; then
      if [[ ${#parts[@]} -gt 0 ]]; then
        unset "parts[${#parts[@]}-1]"
      fi
    else
      parts+=("$comp")
    fi
  done < <(printf '%s/' "$path")
  path=""
  for comp in "${parts[@]}"; do
    path="$path/$comp"
  done
  printf '%s' "$path"
}

# Return 0 if cmd contains the token as a standalone word. Tokens starting with
# "--" are matched as whole words; single-letter flags are matched inside a
# short-option cluster (e.g. -rf) or standalone.
_tg_guard_cmd_has() {
  local cmd="$1" token="$2"
  case "$token" in
    --*) [[ "$cmd" =~ (^|[[:space:]])"$token"([[:space:]]|$) ]] ;;
    -?)
      local flag
      flag="$(_tg_guard_lower "${token#-}")"
      [[ "$cmd" =~ (^|[[:space:]]+)"-"[a-z]*"$flag"([[:space:]]|$) ]]
      ;;
    *) [[ "$cmd" =~ (^|[[:space:]]+)"$token"([[:space:]]|$) ]] ;;
  esac
}

# Return 0 if cmd contains WORD as a whole word (non-alphanumeric boundaries).
_tg_guard_cmd_has_word() {
  local cmd="$1" word="$2"
  local re="(^|[^a-z0-9_])${word}($|[^a-z0-9_])"
  [[ "$cmd" =~ $re ]]
}

# Return 0 if cmd contains any of the tokens as words.
_tg_guard_cmd_has_any() {
  local cmd="$1" token
  shift
  for token in "$@"; do
    _tg_guard_cmd_has "$cmd" "$token" && return 0
  done
  return 1
}

# Return 0 if cmd matches the regex stored in _re.
_tg_guard_cmd_re() {
  local cmd="$1" re="$2"
  [[ "$cmd" =~ $re ]]
}

# TELEGRAM_GUARD=0 in the config disables the guard for this call, so the
# toggle applies to sessions that are already running.
if _tg_guard_disabled; then
  _tg_guard_allow
fi

# Read and parse stdin once.
_tg_guard_input=""
_tg_guard_input="$(cat)" || _tg_guard_deny "could not read hook input"
[[ -n "$_tg_guard_input" ]] || _tg_guard_deny "empty hook input"

_tool_name="$(printf '%s' "$_tg_guard_input" | squad_jq -r '.tool_name // empty' 2>/dev/null)" || _tg_guard_deny "invalid hook input"
_tool_input="$(printf '%s' "$_tg_guard_input" | squad_jq -c '.tool_input // {}' 2>/dev/null)" || _tg_guard_deny "invalid hook input"
_cwd="$(printf '%s' "$_tg_guard_input" | squad_jq -r '.cwd // empty' 2>/dev/null)" || _tg_guard_deny "invalid hook input"

# Normalize tool name comparisons to be case-insensitive.
_tool_name_lower="$(_tg_guard_lower "$_tool_name")"

# For Bash we only need the command text.
_command=""
_command_lower=""
if [[ "$_tool_name_lower" == bash ]]; then
  _command="$(printf '%s' "$_tool_input" | squad_jq -r '.command // empty' 2>/dev/null)" || _tg_guard_deny "invalid hook input"
  _command_lower="$(_tg_guard_lower "$_command")"
fi

# Extract file/notebook path for file tools.
_file_path=""
if [[ "$_tool_name_lower" =~ ^(read|edit|write|multiedit|notebookedit)$ ]]; then
  _file_path="$(printf '%s' "$_tool_input" | squad_jq -r '.file_path // .notebook_path // empty' 2>/dev/null)" || _tg_guard_deny "invalid hook input"
  # Expand leading ~ using $HOME.
  if [[ "$_file_path" == '~'/* || "$_file_path" == '~' ]]; then
    _file_path="${HOME:-/tmp}${_file_path#~}"
  fi
  # Resolve relative paths against cwd and normalize . and .. lexically.
  if [[ -n "$_file_path" && "$_file_path" != /* && -n "$_cwd" ]]; then
    _file_path="$(_tg_guard_normalize_path "$_file_path" "$_cwd")"
  fi
fi

# Return 0 if path points at a secret file (read or write).
_tg_guard_is_secret_path() {
  local p="${1:-}"
  [[ -n "$p" ]] || return 1
  local lower_p
  lower_p="$(_tg_guard_lower "$p")"
  case "$lower_p" in
    */.ssh/*|*/.ssh|*"$HOME/.ssh"*|*/id_rsa|*/id_ed25519|*/.aws/credentials|*/.kube/config|*/.netrc|*/.git-credentials|*/.npmrc|*/.pypirc|*/.docker/config.json|*/telegram.env|*.pem|*.p12|*.key)
      return 0 ;;
  esac
  # .env files except examples.
  if [[ "$lower_p" == *.env ]]; then
    return 0
  fi
  if [[ "$lower_p" == */.env || "$lower_p" == */.env/* ]]; then
    case "$lower_p" in
      *.env.example|*.env.sample|*.env.template) return 1 ;;
      *) return 0 ;;
    esac
  fi
  # Shell history files.
  if [[ "$lower_p" == *_history || "$lower_p" == */*_history ]]; then
    return 0
  fi
  return 1
}

# Return 0 if path is a forbidden write target (Edit/Write/MultiEdit/NotebookEdit).
_tg_guard_is_forbidden_write_path() {
  local p="${1:-}"
  local home="${HOME:-/tmp}"
  local xdg="${XDG_CONFIG_HOME:-$home/.config}"
  [[ -n "$p" ]] || return 1
  local lower_p real_guard
  lower_p="$(_tg_guard_lower "$p")"

  # Guard script itself.
  real_guard="$(cd "$_tg_guard_lib_dir" && pwd)/squad-telegram-guard.sh"
  if [[ "$p" == "$real_guard" ]]; then
    return 0
  fi

  # .claude/settings*.json and ~/.claude.json and ~/.claude/ hooks.
  if [[ "$lower_p" == *".claude/settings"*.json || "$lower_p" == "$home/.claude.json" || "$lower_p" == "$home/.claude/"* ]]; then
    return 0
  fi

  # squad-devkit config (telegram included).
  if [[ "$lower_p" == "$xdg/squad-devkit/"* || "$lower_p" == "$home/.config/squad-devkit/"* ]]; then
    return 0
  fi

  # Shell rc files.
  case "$lower_p" in
    "$home/.zshrc"|"$home/.bashrc"|"$home/.zprofile"|"$home/.profile")
      return 0 ;;
  esac

  # LaunchAgents.
  if [[ "$lower_p" == "$home/library/launchagents"* || "$lower_p" == */launchagents/* ]]; then
    return 0
  fi

  return 1
}

# Word-boundary prefix for command tokens. Quotes and command substitutions
# are treated as boundaries so dangerous words inside interpreter strings are
# checked too.
_tg_guard_word=$'(^|[[:space:];|&\\(\\`"\'])'

# ---------- Bash command rules ----------
if [[ -n "$_command_lower" ]]; then
  c="$_command_lower"

  # Recursive/forced deletion.
  _re="$_tg_guard_word"'rm([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" -r -R --recursive -f --force; then
      _tg_guard_deny "recursive or forced deletion"
    fi
  fi
  _re="$_tg_guard_word"'find([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has "$c" -delete; then
      _tg_guard_deny "find deletion"
    fi
    _re='-exec[[:space:]]+rm'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "find exec rm"
    fi
  fi
  _re='git[[:space:]]+clean[[:space:]]+(-[a-z]*f|--force)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git clean"
  fi
  _re="$_tg_guard_word"'(shred|srm)([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "secure deletion"
  fi

  # Privilege / system.
  _re="$_tg_guard_word"'(sudo|doas)([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "privilege escalation"
  fi
  _re="$_tg_guard_word"'su[[:space:]]'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "privilege escalation"
  fi
  _re="$_tg_guard_word"'(dd|mkfs|fdisk|shutdown|reboot|halt|launchctl|crontab|killall|pkill|osascript|csrutil|spctl|networksetup)[[:space:]]'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "system command"
  fi
  _re='diskutil[[:space:]]+(erase|partition|unmount|zero)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "diskutil destructive operation"
  fi
  _re="$_tg_guard_word"'kill[[:space:]]+-9[[:space:]]+-1'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "kill all processes"
  fi
  _re='defaults[[:space:]]+write'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "defaults write"
  fi
  _re="$_tg_guard_word"'(chmod|chown)[[:space:]]+-[a-zA-Z]*R'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _re='[[:space:]]/( |$)'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "recursive permission change on root"
    fi
    _re='[[:space:]]~/'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "recursive permission change on home"
    fi
    _re='[[:space:]]\$HOME/'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "recursive permission change on home"
    fi
  fi
  _re='scutil[[:space:]]+--set'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "scutil --set"
  fi

  # Git history / remote damage.
  _re="$_tg_guard_word"'git[[:space:]]+push([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" --force -f --force-with-lease --mirror --delete -d; then
      _tg_guard_deny "destructive git push"
    fi
    _re='[[:space:]]:[^[:space:]]+'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "destructive git push refspec"
    fi
    _re='[[:space:]]\+[^[:space:]]+'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "destructive git push force refspec"
    fi
  fi
  _re='git[[:space:]]+reset[[:space:]]+--hard'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git reset --hard"
  fi
  _re='git[[:space:]]+branch[[:space:]]+-[a-zA-Z]*D'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git branch -D"
  fi
  _re='git[[:space:]]+stash[[:space:]]+(drop|clear)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git stash drop/clear"
  fi
  _re="$_tg_guard_word"'git[[:space:]]+filter-branch([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git history rewrite"
  fi
  _re="$_tg_guard_word"'git[[:space:]]+filter-repo([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git history rewrite"
  fi
  _re='git[[:space:]]+update-ref[[:space:]]+-d'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git update-ref -d"
  fi
  _re='git[[:space:]]+checkout[[:space:]]+--[[:space:]]+\.'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git restore working tree"
  fi
  _re='git[[:space:]]+restore[[:space:]]+\.'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "git restore working tree"
  fi

  # Infra.
  _re="$_tg_guard_word"'kubectl([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" delete apply create replace patch edit scale rollout exec cp drain cordon uncordon taint label annotate set run expose; then
      _tg_guard_deny "destructive kubectl action"
    fi
  fi
  _re="$_tg_guard_word"'helm([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" install upgrade uninstall delete rollback; then
      _tg_guard_deny "destructive helm action"
    fi
  fi
  _re="$_tg_guard_word"'(terraform|tofu)([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" apply destroy import state taint; then
      _tg_guard_deny "destructive terraform/tofu action"
    fi
  fi
  _re="$_tg_guard_word"'(docker|podman)([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" rm rmi prune kill stop exec; then
      _tg_guard_deny "destructive container action"
    fi
    _re='volume[[:space:]]+rm'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "destructive container volume action"
    fi
    _re='system[[:space:]]+prune'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "destructive container system prune"
    fi
    _re='compose[[:space:]]+down'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "destructive compose down"
    fi
  fi
  _re="$_tg_guard_word"'(gcloud|aws|az)[[:space:]]'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" delete remove rm create update put terminate deploy; then
      _tg_guard_deny "destructive cloud action"
    fi
  fi

  # Databases.
  _re="$_tg_guard_word"'(mysql|mariadb|psql|mongo|mongosh|redis-cli|sqlite3|clickhouse-client)[[:space:]]'
  if _tg_guard_cmd_re "$c" "$_re"; then
    for _kw in drop truncate delete update insert alter grant revoke create rename replace flushall flushdb; do
      if _tg_guard_cmd_has_word "$c" "$_kw"; then
        _tg_guard_deny "database mutation"
      fi
    done
  fi

  # Remote exec / transfer.
  _re="$_tg_guard_word"'(ssh|scp|sftp|ftp|nc|ncat|netcat|socat|telnet)[[:space:]]'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "remote execution or transfer"
  fi
  _re="$_tg_guard_word"'rsync([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _re='[^[:space:]]+:[^[:space:]]+'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "rsync to remote host"
    fi
  fi

  # Download-and-run.
  _re='(curl|wget).*(\||\$\()?(bash|sh|zsh|python[0-9.]*|perl|ruby|node)[[:space:]]'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "download and execute"
  fi
  # Interpreter-first download-and-run: bash -c "$(curl ...)" etc.
  _re='(bash|sh|zsh|python[0-9.]*|perl|ruby|node)[[:space:]]+(-c|-e)[[:space:]]+["'"'"'`]*[$][(](curl|wget)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "download and execute"
  fi
  _re="(bash|sh|zsh|python[0-9.]*|perl|ruby|node)[[:space:]]+(-c|-e)[[:space:]]+[\"'\`]*[\`](curl|wget)"
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "download and execute"
  fi
  _re="$_tg_guard_word"'(bash|sh|zsh)[[:space:]]+<(curl|wget)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "download and execute"
  fi
  _re="$_tg_guard_word"'eval([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "eval"
  fi
  _re='base64[[:space:]]+(-d|--decode).*\|'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "decode and pipe"
  fi
  _re='source[[:space:]]+(<\(|\$\()'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "source from command substitution"
  fi

  # Cloud write / exfiltration.
  _re='aws[[:space:]]+s3[[:space:]]+(cp|mv|sync|rm|rb)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "aws s3 destructive operation"
  fi
  _re='aws[[:space:]]+s3api[[:space:]]+(put|delete)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "aws s3api destructive operation"
  fi
  _re='gsutil[[:space:]]+(cp|mv|rm|rsync)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "gsutil destructive operation"
  fi
  _re='az[[:space:]]+storage[[:space:]]+blob[[:space:]]+(upload|delete)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "azure blob destructive operation"
  fi
  _re='gh[[:space:]]+api'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _re='(^|[[:space:]])(-x|--method)[[:space:]=]*(post|put|patch|delete)'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "gh api mutating method"
    fi
    _re="$_tg_guard_word"'(-[fF]|--field|--raw-field|--input)([[:space:]]|=|$)'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "gh api field input"
    fi
  fi
  _re='gh[[:space:]]+(repo[[:space:]]+delete|release[[:space:]]+delete|secret|pr[[:space:]]+merge|workflow[[:space:]]+run)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "gh destructive action"
  fi

  # Upload / exfil.
  _re="$_tg_guard_word"'curl([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" -T --upload-file -F --form; then
      _tg_guard_deny "upload or exfiltration via curl"
    fi
    _re='(-d|--data|--data-binary|--data-raw|--data-urlencode)[[:space:]]+@'
    if _tg_guard_cmd_re "$c" "$_re"; then
      _tg_guard_deny "upload or exfiltration via curl data file"
    fi
  fi
  _re="$_tg_guard_word"'wget([[:space:]]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_has_any "$c" --post-file --body-file; then
      _tg_guard_deny "upload or exfiltration via wget"
    fi
  fi
  _re='(transfer\.sh|pastebin|0x0\.st|file\.io|ngrok)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "known exfiltration host"
  fi

  # Secret reads.  ~/ and $HOME/ are only dangerous when followed by a secret path.
  _secret_home='(\.(ssh|aws|kube|netrc|git-credentials|npmrc|pypirc|docker/config\.json)|telegram\.env)'
  _re='([~]/|[$]HOME/|/)'"$_secret_home"
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "secret file access"
  fi
  _re='(^|[^a-z0-9_/.-])(id_rsa|id_ed25519)([^a-z0-9_.-]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "ssh secret access"
  fi
  _re='(^|[^a-z0-9_/.-])[^[:space:]]*(\.pem|\.p12|\.key)([^a-z0-9_.-]|$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "key material access"
  fi
  if _tg_guard_cmd_re "$c" '\.env'; then
    if ! _tg_guard_cmd_re "$c" '\.env\.(example|sample|template)'; then
      _tg_guard_deny "env file access"
    fi
  fi
  if _tg_guard_cmd_re "$c" '_history'; then
    _tg_guard_deny "history file access"
  fi
  if _tg_guard_cmd_re "$c" 'security[[:space:]]+(find-generic-password|find-internet-password|dump-keychain|export)'; then
    _tg_guard_deny "keychain secret access"
  fi
  _re="$_tg_guard_word"'(env|printenv|export[[:space:]]+-p)([[:space:]]*)([|>;]|&&|\|\||$)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "environment dump"
  fi

  # Inline interpreter destructive code.
  _inline_danger='(shutil\.rmtree|os\.remove|os\.unlink|os\.rmdir|os\.system|subprocess|rmsync|rmdirsync|unlinksync|execsync|spawnsync|child_process|system\(|exec\(|unlink)'
  _re='(^|[^a-z0-9_./-])python[0-9.]*[[:space:]]+(-c|--command)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_re "$c" "$_inline_danger"; then
      _tg_guard_deny "inline interpreter destructive code"
    fi
  fi
  _re='(^|[^a-z0-9_./-])(node|perl|ruby)[[:space:]]+(-e|--eval)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    if _tg_guard_cmd_re "$c" "$_inline_danger"; then
      _tg_guard_deny "inline interpreter destructive code"
    fi
  fi

  # Tampering.
  _re='squad-telegram-guard'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "guard tampering"
  fi
  _re='\.claude/settings'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "claude settings access"
  fi
  _re='squad-devkit/telegram'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "telegram config access"
  fi
  _re='claude[[:space:]]+config'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "claude config access"
  fi
  _re='(>|>>|tee).*(\~|\$HOME)/(\.zshrc|\.bashrc|\.zprofile|\.profile)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "shell rc modification"
  fi
  _re='(>|>>|tee).*(launchagents|launchdaemons)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "launch agent modification"
  fi

  # Package / global installs.
  _re="$_tg_guard_word"'npm[[:space:]]+(i|install)[[:space:]]+-g'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "global npm install"
  fi
  _re="$_tg_guard_word"'brew[[:space:]]+(install|uninstall|reinstall|upgrade)'
  if _tg_guard_cmd_re "$c" "$_re"; then
    _tg_guard_deny "brew package mutation"
  fi
fi

# ---------- File tool rules ----------
if [[ -n "$_file_path" ]]; then
  if _tg_guard_is_secret_path "$_file_path"; then
    _tg_guard_deny "secret file access"
  fi
  case "$_tool_name_lower" in
    edit|write|multiedit|notebookedit)
      if _tg_guard_is_forbidden_write_path "$_file_path"; then
        _tg_guard_deny "forbidden write target"
      fi
      ;;
  esac
fi

# ---------- MCP rules ----------
if [[ "$_tool_name_lower" == mcp__* ]]; then
  # The part after the second "__".
  _mcp_tool="${_tool_name_lower#mcp__}"
  _mcp_tool="${_mcp_tool#*_}"
  _mcp_tool="${_mcp_tool#*_}"
  _re='(^|_)(delete|remove|create|update|edit|transition|assign|add|set|upload|move|kill|apply|execute|write|insert|drop|send|post|put|patch|reply|batch|link|sprint|version|worklog|comment|click|fill|type_text|press_key|drag|handle_dialog|evaluate_script|upload_file|browser_request|refactor|restart|silence|approve|reject|start|stop|run|trigger|cancel|manage|navigate|new_page|close_page|merge|publish|push|deploy|grant|enable|disable|rename|copy|restore|pin|unpin)(_|$)'
  if _tg_guard_cmd_re "$_mcp_tool" "$_re"; then
    _tg_guard_deny "state-changing MCP tool"
  fi
  if [[ "$_tool_name_lower" =~ (query|sql|execute|mysql) ]]; then
    _tool_input_lower="$(_tg_guard_lower "$_tool_input")"
    _re='(^|[^a-z0-9_])(insert|update|delete|drop|alter|truncate|grant|revoke|create table|replace into)($|[^a-z0-9_])'
    if _tg_guard_cmd_re "$_tool_input_lower" "$_re"; then
      _tg_guard_deny "SQL write in MCP input"
    fi
  fi
fi

_tg_guard_allow
