#!/usr/bin/env bash
# Sourced by squad-worker.sh: after a successful engine run, execute the
# verification commands the brief declares and record the outcome, so the
# manager reads pass/fail instead of re-running them.
#
# Commands live under the first heading matching "Verification" (any level),
# up to the next heading of the same or higher level: every non-empty line of
# a fenced code block, plus every line starting with "$ ". At most 10 run.
# Each command is bounded by SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT seconds
# (default 300); SQUAD_WORKER_BRIEF_VERIFY=0 disables the step.

# Print the brief's verification commands, one per line.
squad_verify_extract() {
  local file="$1"
  [[ -f "$file" && -r "$file" ]] || return 1
  awk '
    function trim(value) {
      sub(/^[ \t]+/, "", value)
      sub(/[ \t]+$/, "", value)
      return value
    }
    BEGIN { started = 0; fence = 0; level = 0; count = 0 }
    {
      line = $0
      if (!started) {
        if (line ~ /^#+ .*[Vv]erification/) {
          started = 1
          match(line, /^#+/)
          level = RLENGTH
        }
        next
      }
      if (!fence && line ~ /^#+ /) {
        match(line, /^#+/)
        if (RLENGTH <= level) exit
      }
      if (line ~ /^[ \t]*```/) { fence = !fence; next }
      if (fence) {
        command = line
      } else if (line ~ /^\$ /) {
        command = substr(line, 3)
      } else {
        next
      }
      command = trim(command)
      if (command == "" || command ~ /^#/) next
      # A trailing comment only counts when two or more spaces set it off.
      sub(/  +#.*$/, "", command)
      command = trim(command)
      if (command == "") next
      print command
      count++
      if (count >= 10) exit
    }
  ' "$file"
}

# Run commands read on stdin in <dir>, writing a Markdown section to <out-file>
# and printing "<passed> <total>" on stdout.
squad_verify_run() {
  local dir="$1" out="$2" timeout="${SQUAD_WORKER_BRIEF_VERIFY_TIMEOUT:-300}"
  local command rc start elapsed passed=0 total=0 output results
  [[ -d "$dir" ]] || return 1
  [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=300
  output="$(mktemp "${TMPDIR:-/tmp}/squad-verify-output.XXXXXX")" || return 1
  results="$(mktemp "${TMPDIR:-/tmp}/squad-verify-results.XXXXXX")" || {
    rm -f "$output"
    return 1
  }
  while IFS= read -r command; do
    [[ -n "${command//[[:space:]]/}" ]] || continue
    start="$(date +%s)"
    # macOS has no timeout(1); alarm in perl is the portable stand-in.
    if (cd "$dir" && perl -e 'alarm shift; exec @ARGV' "$timeout" /bin/bash -c "$command" </dev/null) >"$output" 2>&1; then
      rc=0
    else
      rc=$?
    fi
    elapsed=$(( $(date +%s) - start ))
    total=$(( total + 1 ))
    if (( rc == 0 )); then
      passed=$(( passed + 1 ))
      printf -- '- PASS `%s` (exit 0, %ss)\n' "$command" "$elapsed" >>"$results"
    else
      printf -- '- FAIL `%s` (exit %s, %ss)\n' "$command" "$rc" "$elapsed" >>"$results"
      tail -n 15 "$output" | sed 's/^/    /' >>"$results"
    fi
  done
  {
    printf '## Auto-verification (%s/%s passed)\n' "$passed" "$total"
    cat "$results"
  } >"$out"
  rm -f "$results" "$output"
  printf '%s %s\n' "$passed" "$total"
}

# Wiring for squad-worker.sh: read the brief on stdin, extract and run its
# verification commands in <dir>, then append the Markdown section to
# <report-file>. Prints "<passed> <total>", or "0 0" when there is nothing to
# run. SQUAD_WORKER_BRIEF_VERIFY=0 disables it; the caller does the same check
# so a disabled run never touches the report.
squad_verify_worker() {
  local dir="$1" report="$2" brief cmds out summary
  brief="$(mktemp "${TMPDIR:-/tmp}/squad-verify-brief.XXXXXX")" || return 1
  cmds="$(mktemp "${TMPDIR:-/tmp}/squad-verify-cmds.XXXXXX")" || {
    rm -f "$brief"
    return 1
  }
  out="$(mktemp "${TMPDIR:-/tmp}/squad-verify-section.XXXXXX")" || {
    rm -f "$brief" "$cmds"
    return 1
  }
  cat >"$brief"
  squad_verify_extract "$brief" >"$cmds" || true
  if [[ ! -s "$cmds" ]]; then
    rm -f "$brief" "$cmds" "$out"
    printf '0 0\n'
    return 0
  fi
  summary="$(squad_verify_run "$dir" "$out" <"$cmds")"
  {
    printf '\n'
    cat "$out"
  } >>"$report"
  rm -f "$brief" "$cmds" "$out"
  printf '%s\n' "$summary"
}
