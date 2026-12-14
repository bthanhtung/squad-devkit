#!/usr/bin/env bash
# Model pricing lookup, bundled catalog fallback, and live sync (models.dev + LiteLLM).

_squad_cost_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! declare -F squad_jq >/dev/null 2>&1; then
  if [[ -f "$_squad_cost_dir/squad-jq.sh" ]]; then
    # shellcheck source=squad-jq.sh
    source "$_squad_cost_dir/squad-jq.sh"
  else
    squad_has_jq() { command -v jq >/dev/null 2>&1; }
    squad_jq() { jq "$@"; }
  fi
fi

squad_cost_bundled_prices() {
  printf '%s\n' "$_squad_cost_dir/model-prices.json"
}

# Prices follow the same project, workspace, then home lookup as worker models.
squad_cost_prices() {
  local start directory file index=0
  for start in "${project_directory:-$PWD}" "${SQUAD_DEVKIT_WORKSPACE:-${SQUAD_WORKTREE_WORKSPACE:-${workspace_root:-$PWD}}}" "${HOME:-}"; do
    index=$((index + 1))
    [[ -d "$start" ]] || continue
    directory="$(cd "$start" && pwd)"
    while :; do
      file="$directory/.squad/prices.json"
      if [[ -e "$file" ]]; then printf '%s\n' "$file"; return; fi
      [[ "$index" != 3 && "$directory" != / ]] || break
      directory="$(dirname "$directory")"
    done
  done
}

# Estimate cost in USD for a model given input, cached_input, and output token counts.
# Supports both {input, cached_input, output} and {inputPer1M, cacheReadPer1M, outputPer1M}.
# Resolves model via: exact -> case-insensitive unique -> canonical tail -> longest dash prefix.
squad_cost_estimate() {
  local file="$1" model_name="$2" input="$3" cached="$4" output="$5"
  [[ -n "$file" && -f "$file" && -r "$file" && -n "$model_name" ]] || return 1
  [[ "$input" =~ ^[0-9]+$ && "$cached" =~ ^[0-9]+$ && "$output" =~ ^[0-9]+$ ]] || return 1
  squad_has_jq || return 1
  # Input includes cached tokens, which are billed at the cached rate instead.
  # shellcheck disable=SC2016
  squad_jq -er --arg model "$model_name" --argjson input "$input" --argjson cached "$cached" --argjson output "$output" '
    def norm_entry:
      if type != "object" then null
      else
        ((.input // .inputPer1M) as $in |
         (.output // .outputPer1M) as $out |
         (.cached_input // .cacheReadPer1M // $in) as $c |
         if ([$in, $c, $out] | all(type == "number" and . >= 0)) then
           {input: $in, cached_input: $c, output: $out}
         else null end)
      end;
    def tail: (split("/") | last);
    def resolve_entry($m):
      (.models // empty) as $models |
      if ($models | type) != "object" then null
      else
        ($m | gsub("^\\s+|\\s+$"; "")) as $q |
        ($q | ascii_downcase) as $ql |
        ($q | tail | ascii_downcase) as $qt |
        ($models[$q] // null) as $exact |
        if $exact != null then $exact
        else
          ([$models | to_entries[] | select((.key | ascii_downcase) == $ql) | .value] | if length == 1 then .[0] else null end) //
          ([$models | to_entries[] | select((.key | tail | ascii_downcase) == $qt) | .value] | if length == 1 then .[0] else null end) //
          ([
            $models | to_entries[] |
            (.key | tail | ascii_downcase) as $kt |
            select(($kt | length) > 0 and ($qt | startswith($kt + "-"))) |
            {len: ($kt | length), val: .value}
          ] | sort_by(-.len) | if length > 0 then .[0].val else null end)
        end
      end;
    select($input >= $cached) |
    resolve_entry($model) | norm_entry | select(. != null) |
    (($input - $cached) * .input + $cached * .cached_input + $output * .output) / 1000000
  ' "$file" 2>/dev/null
}

# Resolve estimate from user/project prices.json first, falling back to bundled catalog.
# Returns 2 if a user prices.json exists but is malformed JSON / invalid schema.
squad_cost_resolve_estimate() {
  local model_name="$1" input="$2" cached="$3" output="$4"
  local prices_file="" estimate="" bundled=""
  prices_file="$(squad_cost_prices)"
  if [[ -n "$prices_file" ]]; then
    if ! squad_jq -e 'type == "object" and (.models | type == "object")' "$prices_file" >/dev/null 2>&1; then
      SQUAD_COST_INVALID_FILE="$prices_file"
      return 2
    fi
    estimate="$(squad_cost_estimate "$prices_file" "$model_name" "$input" "$cached" "$output" || true)"
    if [[ -n "$estimate" ]]; then
      printf '%s\n' "$estimate"
      return 0
    fi
  fi
  bundled="$(squad_cost_bundled_prices)"
  if [[ -f "$bundled" && -r "$bundled" ]]; then
    estimate="$(squad_cost_estimate "$bundled" "$model_name" "$input" "$cached" "$output" || true)"
    if [[ -n "$estimate" ]]; then
      printf '%s\n' "$estimate"
      return 0
    fi
  fi
  return 1
}

# Batch-estimate costs for lines of "<idx>\t<model>\t<in>\t<cached>\t<out>" on stdin.
# Outputs "<idx>\t<cost_usd>" for each matched worker in a single jq invocation.
squad_cost_batch_estimate() {
  squad_has_jq || return 1
  local prices_file="" bundled=""
  prices_file="$(squad_cost_prices)"
  if [[ -n "$prices_file" ]]; then
    if ! squad_jq -e 'type == "object" and (.models | type == "object")' "$prices_file" >/dev/null 2>&1; then
      prices_file=""
    fi
  fi
  bundled="$(squad_cost_bundled_prices)"
  local p_arg="/dev/null" b_arg="/dev/null"
  [[ -n "$prices_file" ]] && p_arg="$prices_file"
  [[ -f "$bundled" && -r "$bundled" ]] && b_arg="$bundled"
  [[ "$p_arg" != "/dev/null" || "$b_arg" != "/dev/null" ]] || return 0

  squad_jq -Rrn \
    --arg pfile "$p_arg" \
    --arg bfile "$b_arg" \
    --slurpfile pdata <(if [[ "$p_arg" != "/dev/null" ]]; then cat "$p_arg"; else echo '{}'; fi) \
    --slurpfile bdata <(if [[ "$b_arg" != "/dev/null" ]]; then cat "$b_arg"; else echo '{}'; fi) '
    def norm_entry:
      if type != "object" then null
      else
        ((.input // .inputPer1M) as $in |
         (.output // .outputPer1M) as $out |
         (.cached_input // .cacheReadPer1M // $in) as $c |
         if ([$in, $c, $out] | all(type == "number" and . >= 0)) then
           {input: $in, cached_input: $c, output: $out}
         else null end)
      end;
    def tail: (split("/") | last);
    def resolve_in($models; $m):
      if ($models | type) != "object" then null
      else
        ($m | gsub("^\\s+|\\s+$"; "")) as $q |
        ($q | ascii_downcase) as $ql |
        ($q | tail | ascii_downcase) as $qt |
        ($models[$q] // null) as $exact |
        if $exact != null then $exact
        else
          ([$models | to_entries[] | select((.key | ascii_downcase) == $ql) | .value] | if length == 1 then .[0] else null end) //
          ([$models | to_entries[] | select((.key | tail | ascii_downcase) == $qt) | .value] | if length == 1 then .[0] else null end) //
          ([
            $models | to_entries[] |
            (.key | tail | ascii_downcase) as $kt |
            select(($kt | length) > 0 and ($qt | startswith($kt + "-"))) |
            {len: ($kt | length), val: .value}
          ] | sort_by(-.len) | if length > 0 then .[0].val else null end)
        end
      end;
    (($pdata[0].models // {}) ) as $pm |
    (($bdata[0].models // {}) ) as $bm |
    inputs | split("\t") | select(length >= 5) |
    .[0] as $idx | .[1] as $m |
    (.[2] | tonumber? // -1) as $in |
    (.[3] | tonumber? // 0) as $cached |
    (.[4] | tonumber? // -1) as $out |
    select($in >= 0 and $cached >= 0 and $out >= 0 and $in >= $cached) |
    (resolve_in($pm; $m) // resolve_in($bm; $m)) | norm_entry | select(. != null) |
    ((($in - $cached) * .input + $cached * .cached_input + $out * .output) / 1000000) as $usd |
    "\($idx)\t\($usd)"
  ' 2>/dev/null || true
}

_squad_cost_fetch() {
  local url="$1" dest="$2"
  case "$url" in
    file://*)
      local src="${url#file://}"
      [[ -f "$src" && -r "$src" ]] && cp "$src" "$dest"
      ;;
    *)
      command -v curl >/dev/null 2>&1 || return 1
      curl -fsSL --connect-timeout 5 --max-time 60 "$url" -o "$dest"
      ;;
  esac
}

# Sync model pricing from models.dev and LiteLLM into ~/.squad/prices.json (or --project / --output).
squad_cost_sync() {
  squad_has_jq || { echo "squad-cost: jq is required to sync prices" >&2; return 1; }
  local out_path="${HOME:-}/.squad/prices.json"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --project)
        out_path="${project_directory:-$PWD}/.squad/prices.json"
        shift
        ;;
      --output)
        [[ $# -ge 2 ]] || { echo "squad-cost: --output requires a path" >&2; return 1; }
        out_path="$2"
        shift 2
        ;;
      --output=*)
        out_path="${1#*=}"
        shift
        ;;
      *)
        echo "squad-cost: unknown sync option: $1" >&2
        return 1
        ;;
    esac
  done

  local models_dev_url="${SQUAD_PRICES_MODELS_DEV_URL:-https://models.dev/api.json}"
  local litellm_url="${SQUAD_PRICES_LITELLM_URL:-https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json}"
  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/squad-price-sync.XXXXXX")" || return 1

  local bundled litellm_raw modelsdev_raw litellm_parsed modelsdev_parsed manual_parsed
  bundled="$(squad_cost_bundled_prices)"
  litellm_raw="$tmpdir/litellm-raw.json"
  modelsdev_raw="$tmpdir/modelsdev-raw.json"
  litellm_parsed="$tmpdir/litellm.json"
  modelsdev_parsed="$tmpdir/modelsdev.json"
  manual_parsed="$tmpdir/manual.json"
  printf '{}\n' >"$litellm_parsed"
  printf '{}\n' >"$modelsdev_parsed"
  printf '{}\n' >"$manual_parsed"

  local ok_sources=0
  if _squad_cost_fetch "$litellm_url" "$litellm_raw" 2>/dev/null; then
    if squad_jq '
      to_entries | map(
        .key as $id | .value as $e |
        select(($e | type) == "object") |
        select((($e.mode // "") | IN("chat", "completion", "responses"))) |
        select(($e.input_cost_per_token | type) == "number" and ($e.output_cost_per_token | type) == "number") |
        select($e.input_cost_per_token >= 0 and $e.output_cost_per_token >= 0) |
        (($e.input_cost_per_token * 1000000)) as $in |
        (($e.output_cost_per_token * 1000000)) as $out |
        ((($e.cache_read_input_token_cost // $e.input_cost_per_token_cache_hit // $e.input_cost_per_token) * 1000000)) as $cached |
        select($cached >= 0) |
        {key: $id, value: {input: $in, cached_input: $cached, output: $out, source: "litellm"}}
      ) | from_entries
    ' "$litellm_raw" >"$litellm_parsed" 2>/dev/null && [[ -s "$litellm_parsed" ]]; then
      ok_sources=$((ok_sources + 1))
    else
      printf '{}\n' >"$litellm_parsed"
    fi
  fi

  if _squad_cost_fetch "$models_dev_url" "$modelsdev_raw" 2>/dev/null; then
    if squad_jq '
      (.providers // .) |
      if type == "object" then
        [to_entries[] | .key as $prov | (.value.models // {}) | if type == "object" then to_entries[] else empty end |
          .key as $id | .value as $m |
          select(($m | type) == "object" and ($m.cost | type) == "object") |
          select(($m.cost.input | type) == "number" and ($m.cost.output | type) == "number") |
          select($m.cost.input >= 0 and $m.cost.output >= 0) |
          ($m.cost.cache_read // $m.cost.input) as $cached |
          select(($cached | type) == "number" and $cached >= 0) |
          {key: $id, value: {input: $m.cost.input, cached_input: $cached, output: $m.cost.output, source: "models.dev"}}
        ] | from_entries
      else {} end
    ' "$modelsdev_raw" >"$modelsdev_parsed" 2>/dev/null && [[ -s "$modelsdev_parsed" ]]; then
      ok_sources=$((ok_sources + 1))
    else
      printf '{}\n' >"$modelsdev_parsed"
    fi
  fi

  if (( ok_sources == 0 )); then
    rm -rf "$tmpdir"
    echo "squad-cost: failed to fetch pricing from models.dev or litellm" >&2
    return 1
  fi

  if [[ -f "$out_path" && -r "$out_path" ]]; then
    squad_jq '
      (.models // {}) | to_entries |
      map(select((.value | type) == "object" and ((.value.source // "manual") == "manual"))) |
      from_entries
    ' "$out_path" >"$manual_parsed" 2>/dev/null || printf '{}\n' >"$manual_parsed"
  fi

  local builtin_models="$tmpdir/builtin.json"
  if [[ -f "$bundled" && -r "$bundled" ]]; then
    squad_jq '.models // {}' "$bundled" >"$builtin_models" 2>/dev/null || printf '{}\n' >"$builtin_models"
  else
    printf '{}\n' >"$builtin_models"
  fi

  local out_dir
  out_dir="$(dirname "$out_path")"
  mkdir -p "$out_dir"
  local tmp_out="$out_dir/.prices.json.tmp.$$"
  local today
  today="$(date -u +%Y-%m-%d 2>/dev/null || echo 'unknown')"

  if ! squad_jq -n \
    --arg updated "$today" \
    --slurpfile b "$builtin_models" \
    --slurpfile l "$litellm_parsed" \
    --slurpfile m "$modelsdev_parsed" \
    --slurpfile u "$manual_parsed" '
    {
      schema_version: 1,
      updated_at: $updated,
      models: (($b[0] // {}) + ($l[0] // {}) + ($m[0] // {}) + ($u[0] // {}))
    }
  ' >"$tmp_out"; then
    rm -f "$tmp_out"
    rm -rf "$tmpdir"
    return 1
  fi

  mv -f "$tmp_out" "$out_path"
  local count
  count="$(squad_jq '.models | length' "$out_path" 2>/dev/null || echo 0)"
  rm -rf "$tmpdir"
  printf 'Synced %s models to %s\n' "$count" "$out_path"
}
