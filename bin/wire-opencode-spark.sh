#!/usr/bin/env bash
#
# wire-opencode-spark.sh — Register the DGX Spark's Qwen4 server as the
# "spark" provider in ~/.config/opencode/opencode.json. Run this on each
# user's machine (macOS or Linux) — not on the Spark itself.
#
# What it does:
#   1. Checks the Spark's API (GET /v1/models with the shared Bearer key)
#      and confirms the model is served before touching any config
#      (skippable with --skip-check).
#   2. Merges the provider block into the OpenCode config with jq
#      (backed up first, idempotent), preserving all existing keys. The
#      API key is referenced as {file:...} so the secret is never copied
#      into opencode.json.
#
# Usage:
#   bin/wire-opencode-spark.sh --host <spark-ip-or-hostname>
#   bin/wire-opencode-spark.sh --help
#
# Flags:
#   --host H           Spark address: LAN IP, mDNS name, or Tailscale
#                      address (e.g. spark.tailnet.ts.net or 100.x.y.z) —
#                      required unless SPARK_HOST is set
#   --port N           API port (default: 8000)
#   --model NAME       Model id the server advertises (default: Qwen4-35B-A3B)
#   --context N        Context window advertised to OpenCode (default: 524288)
#   --api-key-file F   Shared key file (default: ~/.spark-qwen4/api-key)
#   --skip-check       Skip the API reachability check
#   --help             Show this help
#
# Environment overrides:
#   SPARK_HOST, SPARK_PORT, SPARK_MODEL, SPARK_CONTEXT,
#   SPARK_API_KEY_FILE, OPENCODE_CONFIG (for testing)
#
# Prerequisites: jq (brew install jq), curl, and the shared API key copied
# from the Spark (see bin/spark-setup-qwen4.sh output).

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# True when two JSON files hold the same data (ignores formatting/key order),
# so a re-run never rewrites (or backs up) a file whose content is unchanged.
json_equal() { [[ "$(jq -cS . "$1")" == "$(jq -cS . "$2")" ]]; }

HOST="${SPARK_HOST:-}"
PORT="${SPARK_PORT:-8000}"
MODEL="${SPARK_MODEL:-Qwen4-35B-A3B}"
CONTEXT_TOKENS="${SPARK_CONTEXT:-524288}"
API_KEY_FILE="${SPARK_API_KEY_FILE:-$HOME/.spark-qwen4/api-key}"
OPENCODE_CONFIG="${OPENCODE_CONFIG:-$HOME/.config/opencode/opencode.json}"
OUTPUT_TOKENS=32768
DO_CHECK=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host)         [[ $# -ge 2 ]] || die "--host needs a value"; HOST="$2"; shift 2 ;;
    --port)         [[ $# -ge 2 ]] || die "--port needs a value"; PORT="$2"; shift 2 ;;
    --model)        [[ $# -ge 2 ]] || die "--model needs a value"; MODEL="$2"; shift 2 ;;
    --context)      [[ $# -ge 2 ]] || die "--context needs a value"; CONTEXT_TOKENS="$2"; shift 2 ;;
    --api-key-file) [[ $# -ge 2 ]] || die "--api-key-file needs a value"; API_KEY_FILE="$2"; shift 2 ;;
    --skip-check)   DO_CHECK=0; shift ;;
    *) die "Unknown argument: $1 (see --help)" ;;
  esac
done

[[ -n "$HOST" ]] || die "No Spark address. Pass --host <spark-ip-or-hostname> (or set SPARK_HOST)."
[[ "$PORT" =~ ^[0-9]+$ ]] || die "--port must be a number (got '$PORT')."
[[ "$CONTEXT_TOKENS" =~ ^[0-9]+$ ]] || die "--context must be a number (got '$CONTEXT_TOKENS')."
(( CONTEXT_TOKENS > OUTPUT_TOKENS )) || die "--context ($CONTEXT_TOKENS) must be above the output limit ($OUTPUT_TOKENS)."
INPUT_TOKENS=$(( CONTEXT_TOKENS - OUTPUT_TOKENS ))   # repo convention: input = context - output
command -v curl >/dev/null 2>&1 || die "curl not found."
command -v jq >/dev/null 2>&1 || die "jq not found. Install it with: brew install jq"

[[ -f "$OPENCODE_CONFIG" ]] || die "No OpenCode config at $OPENCODE_CONFIG. Start OpenCode once (or create the file) and re-run."

[[ -s "$API_KEY_FILE" ]] || die "No shared API key at $API_KEY_FILE. Copy it from the Spark:
    scp <user>@<spark>:~/.spark-qwen4/api-key $API_KEY_FILE
    chmod 600 $API_KEY_FILE
  (Or point --api-key-file / SPARK_API_KEY_FILE at it.)"
API_KEY="$(tr -d '[:space:]' < "$API_KEY_FILE")"

BASE_URL="http://$HOST:$PORT/v1"

# --- Check the server before touching any config ----------------------------------

if (( DO_CHECK )); then
  log "Checking $BASE_URL/models ..."
  models_response="$(curl -sf --max-time 10 -H "Authorization: Bearer $API_KEY" "$BASE_URL/models" || true)"
  if [[ -z "$models_response" ]]; then
    die "Could not reach $BASE_URL/models with the stored key. Check:
    - the Spark is up and bin/spark-run-qwen4.sh is serving (docker logs qwen4 on the Spark)
    - --host is a reachable Spark address (LAN IP, mDNS name, or Tailscale address; tailnet needs Tailscale running here)
    - the key at $API_KEY_FILE matches the server's (re-copy it after rotating)
  Use --skip-check to wire the config anyway."
  fi
  served_ids="$(printf '%s' "$models_response" | jq -r '.data[]?.id // empty' 2>/dev/null || true)"
  if [[ -n "$served_ids" ]] && ! printf '%s\n' "$served_ids" | grep -qxF "$MODEL"; then
    warn "The server is up but does not advertise '$MODEL' (it serves: $(printf '%s' "$served_ids" | tr '\n' ' '))."
    warn "Continuing anyway — check --model / SERVED_MODEL_NAME on the Spark."
  else
    log "Server reachable; model '$MODEL' is served."
  fi
fi

# --- Merge the provider into the OpenCode config ------------------------------------
# opencode substitutes {file:...} at load time, so the secret never lands in
# opencode.json. Same schema as the omlx provider in bin/run-qwen4.sh.

provider_block="$(jq -n \
  --arg baseURL "$BASE_URL" \
  --arg apiKey "{file:$API_KEY_FILE}" \
  --arg modelId "$MODEL" \
  --argjson context "$CONTEXT_TOKENS" \
  --argjson input "$INPUT_TOKENS" \
  --argjson output "$OUTPUT_TOKENS" '{
    package: "@opencode/ai/providers/openai-compatible",
    name: "DGX Spark (Qwen4 NVFP4)",
    settings: { baseURL: $baseURL, apiKey: $apiKey },
    models: {
      ($modelId): {
        name: "Qwen4 35B-A3B (DGX Spark, NVFP4)",
        limit: { context: $context, input: $input, output: $output },
        capabilities: { input: ["text", "image"], output: ["text"], tools: true }
      }
    }
  }')"

tmp="$(mktemp)"
jq --argjson block "$provider_block" '.providers //= {} | .providers.spark = $block' \
  "$OPENCODE_CONFIG" > "$tmp"
if json_equal "$tmp" "$OPENCODE_CONFIG"; then
  rm -f "$tmp"
  log "OpenCode 'spark' provider already up to date."
else
  backup="$OPENCODE_CONFIG.bak.$(date +%Y%m%d-%H%M%S)"
  cp "$OPENCODE_CONFIG" "$backup"
  log "Backed up OpenCode config to $backup"
  mv "$tmp" "$OPENCODE_CONFIG"
  log "Registered 'spark' provider in $OPENCODE_CONFIG (model: $MODEL @ ${CONTEXT_TOKENS} ctx via $BASE_URL)."
fi

cat <<EOF

Done. Use it from OpenCode:
  opencode --model spark/$MODEL
  (or pick "Qwen4 35B-A3B (DGX Spark, NVFP4)" from the model picker)

Notes:
  - Context window advertised to OpenCode: $CONTEXT_TOKENS tokens.
  - Both users share the one API key at $API_KEY_FILE; rotate it by
    deleting it on the Spark, re-running bin/spark-setup-qwen4.sh there, then
    re-copying it to every machine and re-running this script.
  - Qwen4 thinks by default; per-request reasoning effort is controlled with
    chat_template_kwargs {"reasoning_effort": "none|low|high|xhigh"}
    ("medium" is rejected by the template).
EOF