#!/usr/bin/env bash
# Brief lint: a worker needs a few named sections to start without a fix
# round. Sourced by squad-worker; prints the missing section names, one per
# line, and always exits 0.

# Fix rounds and continue rounds reference the original brief.
squad_brief_lint_skips() {
  local head
  head="$(printf '%s\n' "${1:-}" | head -n 5 | tr '[:upper:]' '[:lower:]')"
  case "$head" in
    *"fix round"*|*"continue round"*|*"fix:"*) return 0 ;;
  esac
  return 1
}

# squad_brief_lint_has <brief> <phrase>...: true when a line, after dropping
# leading heading/bullet markers and spaces, starts with one of the phrases.
squad_brief_lint_has() {
  local brief="$1" line normalized phrase
  shift
  while IFS= read -r line; do
    normalized="$(printf '%s' "$line" | sed 's/^[[:space:]#*-]*//' | tr '[:upper:]' '[:lower:]')"
    for phrase in "$@"; do
      if [[ "$normalized" == "$phrase" || "$normalized" == "$phrase"* ]]; then
        return 0
      fi
    done
  done <<< "$brief"
  return 1
}

# squad_brief_lint <role> <brief-text>: prints the missing section names, one
# per line. Read-only roles report instead of owning files and verifying.
squad_brief_lint() {
  local role brief
  role="$(printf '%s' "${1:-dev}" | tr '[:upper:]' '[:lower:]')"
  brief="${2:-}"
  squad_brief_lint_skips "$brief" && return 0
  case "$role" in
    reviewer|qa-po|researcher|docs)
      squad_brief_lint_has "$brief" acceptance report || printf 'Acceptance\n'
      ;;
    *)
      squad_brief_lint_has "$brief" "files you own" "files:" "owned files" || printf 'Files you own\n'
      squad_brief_lint_has "$brief" acceptance || printf 'Acceptance\n'
      squad_brief_lint_has "$brief" verification || printf 'Verification\n'
      ;;
  esac
  return 0
}
