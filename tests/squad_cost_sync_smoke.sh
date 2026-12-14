#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/squad-cost-sync.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/home"
mkdir -p "$HOME/.squad" "$tmp/ws"
cd "$tmp/ws"

# 1. Bundled catalog fallback + model normalization & prefix matching.
source "$repo/scripts/lib/squad-cost.sh"
est_exact="$(squad_cost_resolve_estimate "gpt-6.2-sol" 1000000 500000 100000)"
[[ "$est_exact" == "2.05" ]] || { echo "FAIL: exact bundled estimate got '$est_exact'" >&2; exit 1; }

est_tail="$(squad_cost_resolve_estimate "openai/GPT-6.2-SOL" 1000000 500000 100000)"
[[ "$est_tail" == "2.05" ]] || { echo "FAIL: tail/case-insensitive estimate got '$est_tail'" >&2; exit 1; }

est_prefix="$(squad_cost_resolve_estimate "gpt-6.2-sol-2026-12-01" 1000000 500000 100000)"
[[ "$est_prefix" == "2.05" ]] || { echo "FAIL: prefix estimate got '$est_prefix'" >&2; exit 1; }

# 2. Live sync via mock models.dev + litellm file:// URLs, preserving manual overrides.
cat >"$tmp/modelsdev.json" <<'JSON'
{
  "openai": {
    "models": {
      "sync-test-model": {
        "cost": { "input": 4.0, "cache_read": 0.4, "output": 16.0 }
      }
    }
  }
}
JSON

cat >"$tmp/litellm.json" <<'JSON'
{
  "litellm-only-model": {
    "mode": "chat",
    "input_cost_per_token": 0.000003,
    "cache_read_input_token_cost": 0.0000003,
    "output_cost_per_token": 0.000015
  },
  "sync-test-model": {
    "mode": "chat",
    "input_cost_per_token": 0.000099,
    "output_cost_per_token": 0.000099
  }
}
JSON

cat >"$HOME/.squad/prices.json" <<'JSON'
{
  "schema_version": 1,
  "models": {
    "manual-override-model": { "input": 9.0, "cached_input": 1.0, "output": 45.0, "source": "manual" }
  }
}
JSON

sync_out="$(SQUAD_PRICES_MODELS_DEV_URL="file://$tmp/modelsdev.json" \
  SQUAD_PRICES_LITELLM_URL="file://$tmp/litellm.json" \
  bash "$repo/scripts/squad-devkit.sh" --sync-prices)"
grep -q '^Synced ' <<<"$sync_out" || { echo "FAIL: unexpected sync output: $sync_out" >&2; exit 1; }

# models.dev overrides litellm for sync-test-model; litellm-only-model & manual-override-model & bundled are present.
est_md="$(squad_cost_resolve_estimate "sync-test-model" 1000000 0 0)"
[[ "$est_md" == "4" || "$est_md" == "4.0" ]] || { echo "FAIL: models.dev price expected 4, got '$est_md'" >&2; exit 1; }

est_ll="$(squad_cost_resolve_estimate "litellm-only-model" 1000000 0 0)"
[[ "$est_ll" == "3" || "$est_ll" == "3.0" ]] || { echo "FAIL: litellm price expected 3, got '$est_ll'" >&2; exit 1; }

est_man="$(squad_cost_resolve_estimate "manual-override-model" 1000000 0 0)"
[[ "$est_man" == "9" || "$est_man" == "9.0" ]] || { echo "FAIL: manual override expected 9, got '$est_man'" >&2; exit 1; }

echo "PASS: squad_cost_sync_smoke"
