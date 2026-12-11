#!/usr/bin/env bash
# squad-worker-stats.sh - `squad-worker --stats` and the per engine/model part
# of `squad-devkit --stats`: outcomes, cost and failure reasons from the
# .status files under .squad/workers.

if declare -F worker_stats_report >/dev/null 2>&1; then
  return 0 2>/dev/null || true
fi

# Resolve the workspace that holds .squad/workers: an explicit root,
# SQUAD_DEVKIT_PROJECT_ROOT or SQUAD_DEVKIT_WORKSPACE, else the nearest ancestor
# with .squad, else the starting directory.
worker_stats_workspace() {
  local directory="${1:-${SQUAD_DEVKIT_PROJECT_ROOT:-${SQUAD_DEVKIT_WORKSPACE:-$PWD}}}"
  local start="$directory"
  while :; do
    if [[ -d "$directory/.squad" ]]; then
      printf '%s\n' "$directory"
      return 0
    fi
    [[ "$directory" == / || "$directory" == . || -z "$directory" ]] && break
    directory="$(dirname "$directory")"
  done
  printf '%s\n' "$start"
}

# One pass over the status files groups finished runs by engine/model (counts,
# cost, duration) and counts the normalised failure reasons. A running worker has
# no outcome yet and is not counted. Digits in failure reasons are normalised so
# "timed out after 45m" and "timed out after 5m" count as one reason.
_worker_stats_awk='
function trim(text) { gsub(/^[ \t]+|[ \t]+$/, "", text); return text }
function median(values,   n, list, i, j, value) {
  n = split(values, list, " ")
  if (n == 0) return ""
  for (i = 1; i <= n; i++) list[i] += 0
  for (i = 2; i <= n; i++) {
    value = list[i]
    for (j = i - 1; j > 0 && list[j] > value; j--) list[j + 1] = list[j]
    list[j + 1] = value
  }
  if (n % 2 == 1) return list[(n + 1) / 2]
  return (list[n / 2] + list[n / 2 + 1]) / 2
}
function record(   state, label, seconds, reason) {
  if (v["started"] !~ /^[0-9]+$/) return
  if (cutoff != "" && v["started"] + 0 < cutoff) return
  state = v["state"]
  if (state == "running") return
  label = (v["engine"] == "" ? "-" : v["engine"])
  if (v["model"] != "") label = label "/" v["model"]
  runs[label]++
  total++
  if (state == "completed") completed[label]++
  else if (state == "partial") partial[label]++
  else if (state == "stopped") stopped[label]++
  else failed[label]++
  if (v["cost_status"] ~ /^(reported|estimated)$/ && v["cost_usd"] ~ /^[0-9]+([.][0-9]+)?$/) {
    cost[label] += v["cost_usd"]
    known[label]++
  } else {
    unknown[label]++
  }
  if (v["finished"] ~ /^[0-9]+$/ && v["finished"] + 0 >= v["started"] + 0) {
    seconds = v["finished"] - v["started"]
    durations[label] = (durations[label] == "" ? seconds : durations[label] " " seconds)
  }
  reason = trim(v["reason"])
  if (state != "partial" && reason != "") {
    gsub(/[0-9]+/, "N", reason)
    reasons[reason]++
  }
}
FNR == 1 { if (NR > 1) record(); split("", v) }
{ pos = index($0, "="); if (pos) v[substr($0, 1, pos - 1)] = substr($0, pos + 1) }
END {
  if (NR) record()
  if (!total) { print "No finished worker runs found."; exit }
  n = 0
  for (k in runs) keys[++n] = k
  for (i = 2; i <= n; i++) {
    key = keys[i]
    for (j = i - 1; j > 0 && (runs[keys[j]] < runs[key] || (runs[keys[j]] == runs[key] && keys[j] > key)); j--) keys[j + 1] = keys[j]
    keys[j + 1] = key
  }
  label_width = 12
  runs_width = 4
  completed_width = 9
  partial_width = 7
  failed_width = 6
  stopped_width = 7
  success_width = 8
  cost_width = 4
  median_width = 10
  for (i = 1; i <= n; i++) {
    k = keys[i]
    success[k] = sprintf("%d%%", (completed[k] * 100 + runs[k] / 2) / runs[k])
    cost_text[k] = (known[k] ? sprintf("$%.2f", cost[k]) : "unknown")
    if (known[k] && unknown[k]) cost_text[k] = cost_text[k] " (+" unknown[k] " unknown)"
    median_text[k] = (durations[k] == "" ? "-" : sprintf("%.1f", median(durations[k]) / 60))
    if (length(k) > label_width) label_width = length(k)
    if (length(runs[k]) > runs_width) runs_width = length(runs[k])
    if (length(completed[k]) > completed_width) completed_width = length(completed[k])
    if (length(partial[k]) > partial_width) partial_width = length(partial[k])
    if (length(failed[k]) > failed_width) failed_width = length(failed[k])
    if (length(stopped[k]) > stopped_width) stopped_width = length(stopped[k])
    if (length(success[k]) > success_width) success_width = length(success[k])
    if (length(cost_text[k]) > cost_width) cost_width = length(cost_text[k])
    if (length(median_text[k]) > median_width) median_width = length(median_text[k])
  }
  printf "%-*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s\n", \
    label_width, "Engine/model", runs_width, "Runs", completed_width, "Completed", \
    partial_width, "Partial", failed_width, "Failed", stopped_width, "Stopped", \
    success_width, "Success%", cost_width, "Cost", median_width, "Median min"
  separator_width = label_width + runs_width + completed_width + partial_width + \
    failed_width + stopped_width + success_width + cost_width + median_width + 16
  separator = ""
  for (i = 0; i < separator_width; i++) separator = separator "-"
  print separator
  for (i = 1; i <= n; i++) {
    k = keys[i]
    printf "%-*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s\n", \
      label_width, k, runs_width, runs[k] + 0, completed_width, completed[k] + 0, \
      partial_width, partial[k] + 0, failed_width, failed[k] + 0, stopped_width, stopped[k] + 0, \
      success_width, success[k], cost_width, cost_text[k], median_width, median_text[k]
  }
  print ""
  print "Top failure reasons:"
  rn = 0
  for (k in reasons) r_keys[++rn] = k
  for (i = 2; i <= rn; i++) {
    key = r_keys[i]
    for (j = i - 1; j > 0 && (reasons[r_keys[j]] < reasons[key] || (reasons[r_keys[j]] == reasons[key] && r_keys[j] > key)); j--) r_keys[j + 1] = r_keys[j]
    r_keys[j + 1] = key
  }
  if (rn == 0) { print "  none"; exit }
  if (rn > 5) rn = 5
  count_width = 1
  for (i = 1; i <= rn; i++) if (length(reasons[r_keys[i]]) > count_width) count_width = length(reasons[r_keys[i]])
  for (i = 1; i <= rn; i++) printf "  %*s  %s\n", count_width, reasons[r_keys[i]], r_keys[i]
}
'

# Print the per engine/model table and the top failure reasons for one
# workspace. Arguments: workspace root, optional days window (empty means all
# runs).
worker_stats_report() {
  local workspace_root="$1"
  local since_days="${2:-}"
  local directory="$workspace_root/.squad/workers"
  local status_file cutoff=""
  local -a status_files=()
  for status_file in "$directory"/*.status; do
    [[ -f "$status_file" ]] && status_files+=("$status_file")
  done
  if (( ${#status_files[@]} == 0 )); then
    echo "No worker runs found."
    return 0
  fi
  if [[ -n "$since_days" ]]; then
    # 10# keeps a leading zero from being read as octal.
    cutoff=$(( $(date +%s) - 10#$since_days * 86400 ))
  fi
  awk -v cutoff="$cutoff" "$_worker_stats_awk" "${status_files[@]}"
}
