#!/usr/bin/env bash
#
# run-qwen4.sh — Download Qwen4-35B-A3B (MLX, with MTP head) and serve it
# through oMLX, tuned for OpenCode with a 256K context window.
#
# What it does:
#   1. Downloads mlx-community/Qwen4-35B-A3B-oQ4e-mtp into ~/.omlx/models/
#      (skipped if already present; override with MODEL_REPO).
#   2. Merges per-model oMLX settings into ~/.omlx/model_settings.json
#      (backed up first, merged with jq, idempotent):
#        - Qwen4 sampling (temp 1.0, top_p 0.95, top_k 20, min_p 0,
#          presence/repetition penalty off; same as ai-tools' medium tier)
#        - Lightning MTP speculative decoding, when the checkpoint ships
#          mtp.* weights (disable with --no-mtp)
#        - a thinking budget (THINKING_BUDGET tokens) that forces </think>
#          so runaway reasoning loops can't stall agentic sessions
#        - trust_remote_code, when the checkpoint ships its own tokenizer
#          code (the oQ4e-mtp checkpoint requires it)
#   3. Registers an "omlx" provider in ~/.config/opencode/opencode.json
#      (backed up first, merged with jq, idempotent) with the model exposed
#      at a 256K context window, authenticating with ~/.omlx/api-key.
#   4. Starts the oMLX server:
#        - default:      background service via `omlx start` (restarted if
#                        model settings changed while it was running)
#        - --foreground: `omlx serve` attached to this terminal with
#                        long-context optimizations (paged SSD KV cache +
#                        hot cache tier)
#        - --expose:     also binds 0.0.0.0 so VMs/LAN machines can connect
#   5. Waits for the API and prints how to use it from OpenCode and VMs.
#
# All API calls authenticate with the key in ~/.omlx/api-key (created by
# bin/setup-omlx.sh; generated here on first --expose run if missing).
#
# Usage:
#   bin/run-qwen4.sh                  download (if needed), start server, wire up opencode
#   bin/run-qwen4.sh --expose         accept connections from VMs/LAN (0.0.0.0 + API key)
#   bin/run-qwen4.sh --foreground     run `omlx serve` attached to this terminal
#   bin/run-qwen4.sh --smoke          additionally send one test chat completion
#   bin/run-qwen4.sh --no-mtp         disable MTP speculative decoding for the model
#   bin/run-qwen4.sh --no-opencode    skip the opencode.json merge
#   bin/run-qwen4.sh --no-download    skip the model download step
#   bin/run-qwen4.sh --stop           stop the script-managed background server (--expose)
#   bin/run-qwen4.sh --help           show this help
#
# Environment overrides:
#   MODEL_REPO         Hugging Face repo to download (default: mlx-community/Qwen4-35B-A3B-oQ4e-mtp);
#                      its basename becomes the oMLX model id / directory name
#   CONTEXT_TOKENS     context window advertised to opencode (default: 262144 = 256K)
#   THINKING_BUDGET    max reasoning tokens per response before oMLX forces the
#                      answer (default: 12288; 0 disables the budget)
#   PORT               oMLX API port (default: 8000)
#   HOT_CACHE_MAX_SIZE in-memory KV hot-cache size, foreground/expose mode (default: 25%)
#   PROVIDER_BASE_URL  API base URL written into the opencode config
#                      (default: http://localhost:$PORT/v1; set to this Mac's LAN IP
#                      if opencode itself runs inside a VM)
#
# Prerequisite: bin/setup-omlx.sh

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,57p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# True when two JSON files hold the same data (ignores formatting/key order),
# so a re-run never rewrites (or backs up) a file whose content is unchanged.
json_equal() { [[ "$(jq -cS . "$1")" == "$(jq -cS . "$2")" ]]; }

# --- Configuration -----------------------------------------------------------

MODEL_REPO="${MODEL_REPO:-mlx-community/Qwen4-35B-A3B-oQ4e-mtp}"
MODEL_ID="${MODEL_REPO##*/}"             # directory name under models dir == oMLX model id
OMLX_HOME="${OMLX_HOME:-$HOME/.omlx}"
MODEL_DIR="$OMLX_HOME/models/$MODEL_ID"
CACHE_DIR="$OMLX_HOME/cache"
API_KEY_FILE="$OMLX_HOME/api-key"                  # shared with bin/setup-omlx.sh and opencode
SETTINGS_FILE="$OMLX_HOME/settings.json"           # oMLX server settings (auth lives here)
MODEL_SETTINGS_FILE="$OMLX_HOME/model_settings.json"
PID_FILE="$OMLX_HOME/omlx-serve.pid"               # script-managed background server
LOG_FILE="$OMLX_HOME/logs/omlx-serve.log"
PORT="${PORT:-8000}"
BASE_URL="http://localhost:$PORT/v1"
PROVIDER_BASE_URL="${PROVIDER_BASE_URL:-$BASE_URL}" # written into opencode config
CONTEXT_TOKENS="${CONTEXT_TOKENS:-262144}"   # 256K
OUTPUT_TOKENS=32768
INPUT_TOKENS=$(( CONTEXT_TOKENS - OUTPUT_TOKENS ))
THINKING_BUDGET="${THINKING_BUDGET:-12288}"
HOT_CACHE_MAX_SIZE="${HOT_CACHE_MAX_SIZE:-25%}"  # of unified memory, foreground/expose mode

[[ "$THINKING_BUDGET" =~ ^[0-9]+$ ]] || die "THINKING_BUDGET must be a non-negative integer (got '$THINKING_BUDGET')."
(( THINKING_BUDGET == 0 || THINKING_BUDGET < OUTPUT_TOKENS )) \
  || die "THINKING_BUDGET ($THINKING_BUDGET) must be below the output limit ($OUTPUT_TOKENS) to leave room for the answer."

MODE="daemon"        # daemon | foreground
EXPOSE=0             # bind 0.0.0.0 with API-key auth (--expose)
DO_DOWNLOAD=1
DO_OPENCODE=1
DO_SMOKE=0
DO_STOP=0
USE_MTP=1

for arg in "$@"; do
  case "$arg" in
    --foreground|-f) MODE="foreground" ;;
    --daemon)        MODE="daemon" ;;
    --expose)        EXPOSE=1 ;;
    --no-download)   DO_DOWNLOAD=0 ;;
    --no-opencode)   DO_OPENCODE=0 ;;
    --no-mtp)        USE_MTP=0 ;;
    --smoke)         DO_SMOKE=1 ;;
    --stop)          DO_STOP=1 ;;
    *) die "Unknown argument: $arg (see --help)" ;;
  esac
done

command -v omlx >/dev/null 2>&1 || die "omlx not found. Run bin/setup-omlx.sh first."
command -v curl >/dev/null 2>&1 || die "curl not found."

# --- --stop: tear down the script-managed background server ---------------------

if (( DO_STOP )); then
  if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
    pid="$(cat "$PID_FILE")"
    kill "$pid"
    rm -f "$PID_FILE"
    log "Stopped script-managed oMLX server (pid $pid)."
  else
    die "No script-managed oMLX server running (no live pid in $PID_FILE). If it was started with 'omlx start', use: omlx stop"
  fi
  exit 0
fi

command -v jq >/dev/null 2>&1 || die "jq not found (needed for oMLX/opencode config merges). Install with: brew install jq"

# --- API key -------------------------------------------------------------------
# bin/setup-omlx.sh enables auth for every client and stores the shared key at
# ~/.omlx/api-key. --expose without a key generates one (oMLX refuses
# non-loopback binds without a key).

API_KEY=""
if [[ -s "$API_KEY_FILE" ]]; then
  API_KEY="$(tr -d '[:space:]' < "$API_KEY_FILE")"
elif (( EXPOSE )); then
  mkdir -p "$OMLX_HOME"
  if command -v openssl >/dev/null 2>&1; then
    API_KEY="$(openssl rand -hex 32)"
  else
    API_KEY="$(uuidgen | tr -d '-')$(uuidgen | tr -d '-')"
  fi
  ( umask 077; printf '%s' "$API_KEY" > "$API_KEY_FILE" )
  log "Generated oMLX API key -> $API_KEY_FILE (mode 0600). VMs need it as a Bearer token."
else
  warn "No API key at $API_KEY_FILE — run bin/setup-omlx.sh to enable API-key auth."
fi

if [[ -n "$API_KEY" && -f "$SETTINGS_FILE" ]]; then
  server_key="$(jq -r '.auth.api_key // empty' "$SETTINGS_FILE" 2>/dev/null || true)"
  if [[ -n "$server_key" && "$server_key" != "$API_KEY" && "$MODE" == "daemon" && $EXPOSE -eq 0 ]]; then
    die "$API_KEY_FILE does not match the key in $SETTINGS_FILE. Re-run bin/setup-omlx.sh to sync them."
  fi
fi

auth_header=()
if [[ -n "$API_KEY" ]]; then
  auth_header=(-H "Authorization: Bearer $API_KEY")
fi

# --- Step 1: model download ---------------------------------------------------

if (( DO_DOWNLOAD )); then
  if [[ -d "$MODEL_DIR" ]] && [[ -n "$(ls -A "$MODEL_DIR" 2>/dev/null)" ]]; then
    log "Model already downloaded at $MODEL_DIR — skipping."
  else
    if command -v hf >/dev/null 2>&1; then
      hf_cmd=(hf)
    elif command -v uvx >/dev/null 2>&1; then
      hf_cmd=(uvx --from huggingface_hub hf)
    else
      die "No 'hf' CLI. Install with: pipx install huggingface_hub  (or brew install uv)"
    fi
    log "Downloading $MODEL_REPO -> $MODEL_DIR (tens of GB; resumes if interrupted) ..."
    mkdir -p "$MODEL_DIR"
    "${hf_cmd[@]}" download "$MODEL_REPO" --local-dir "$MODEL_DIR"
    log "Download complete."
  fi
else
  [[ -d "$MODEL_DIR" ]] || warn "Model directory $MODEL_DIR does not exist and --no-download was passed."
fi

# --- Step 2: per-model oMLX settings ---------------------------------------------
# Sampling mirrors ai-tools' Qwen4 profile (lib/models/medium.sh). The thinking
# budget is the loop guard: oMLX counts reasoning tokens and forces </think>
# once the budget is spent, so the model has to answer or call a tool.

has_mtp=false
if [[ -f "$MODEL_DIR/model.safetensors.index.json" ]] \
   && jq -e '[.weight_map | keys[] | select(startswith("mtp.") or contains(".mtp."))] | length > 0' \
        "$MODEL_DIR/model.safetensors.index.json" >/dev/null 2>&1; then
  has_mtp=true
fi
mtp_enabled=false
if (( USE_MTP )); then
  if [[ "$has_mtp" == true ]]; then
    mtp_enabled=true
  else
    warn "$MODEL_ID ships no mtp.* weights — MTP speculative decoding stays off."
  fi
fi

needs_remote_code=false
if [[ -f "$MODEL_DIR/tokenizer_config.json" ]] \
   && jq -e '.auto_map != null' "$MODEL_DIR/tokenizer_config.json" >/dev/null 2>&1; then
  needs_remote_code=true
fi

model_settings_changed=0
if [[ -d "$MODEL_DIR" ]]; then
  patch="$(jq -n \
    --argjson mtp "$mtp_enabled" \
    --argjson budget "$THINKING_BUDGET" \
    --argjson remote "$needs_remote_code" '{
      temperature: 1.0,
      top_p: 0.95,
      top_k: 20,
      min_p: 0.0,
      presence_penalty: 0.0,
      repetition_penalty: 1.0,
      mtp_enabled: $mtp,
      thinking_budget_enabled: ($budget > 0),
      thinking_budget_tokens: (if $budget > 0 then $budget else null end)
    } + (if $remote then { trust_remote_code: true } else {} end)')"

  tmp="$(mktemp)"
  if [[ -f "$MODEL_SETTINGS_FILE" ]]; then
    jq --arg id "$MODEL_ID" --argjson patch "$patch" \
      '.version //= 4 | .models //= {} | .models[$id] = ((.models[$id] // {}) + $patch)' \
      "$MODEL_SETTINGS_FILE" > "$tmp"
  else
    jq -n --arg id "$MODEL_ID" --argjson patch "$patch" '{ version: 4, models: { ($id): $patch } }' > "$tmp"
  fi

  if [[ -f "$MODEL_SETTINGS_FILE" ]] && json_equal "$tmp" "$MODEL_SETTINGS_FILE"; then
    rm -f "$tmp"
    log "oMLX model settings for $MODEL_ID already up to date."
  else
    if [[ -f "$MODEL_SETTINGS_FILE" ]]; then
      backup="$MODEL_SETTINGS_FILE.bak.$(date +%Y%m%d-%H%M%S)"
      cp "$MODEL_SETTINGS_FILE" "$backup"
      log "Backed up oMLX model settings to $backup"
    fi
    mv "$tmp" "$MODEL_SETTINGS_FILE"
    model_settings_changed=1
    log "Set oMLX model settings for $MODEL_ID (MTP: $mtp_enabled, thinking budget: $THINKING_BUDGET, trust_remote_code: $needs_remote_code)."
  fi
  if [[ "$needs_remote_code" == true ]]; then
    warn "$MODEL_ID runs tokenizer code shipped in its HF repo (trust_remote_code). Review $MODEL_DIR/*.py if that matters to you."
  fi
fi

# --- Step 3: opencode provider config ------------------------------------------

OPENCODE_CONFIG="$HOME/.config/opencode/opencode.json"
if (( DO_OPENCODE )); then
  if [[ ! -f "$OPENCODE_CONFIG" ]]; then
    warn "No opencode config at $OPENCODE_CONFIG — skipping merge."
  else
    # opencode substitutes {file:...} at load time, so the secret never lands
    # in opencode.json. Omitted when there is no key file.
    api_key_ref=""
    [[ -s "$API_KEY_FILE" ]] && api_key_ref="{file:$API_KEY_FILE}"

    provider_block="$(jq -n \
      --arg baseURL "$PROVIDER_BASE_URL" \
      --arg apiKey "$api_key_ref" \
      --arg modelId "$MODEL_ID" \
      --argjson context "$CONTEXT_TOKENS" \
      --argjson input "$INPUT_TOKENS" \
      --argjson output "$OUTPUT_TOKENS" '{
        package: "@opencode/ai/providers/openai-compatible",
        name: "oMLX (local)",
        settings: ({ baseURL: $baseURL } + (if $apiKey != "" then { apiKey: $apiKey } else {} end)),
        models: {
          ($modelId): {
            name: "Qwen4 35B-A3B (\($modelId), local)",
            limit: { context: $context, input: $input, output: $output },
            capabilities: { input: ["text", "image"], output: ["text"], tools: true }
          }
        }
      }')"

    tmp="$(mktemp)"
    jq --argjson block "$provider_block" '.providers //= {} | .providers.omlx = $block' \
      "$OPENCODE_CONFIG" > "$tmp"
    if json_equal "$tmp" "$OPENCODE_CONFIG"; then
      rm -f "$tmp"
      log "opencode 'omlx' provider already up to date."
    else
      backup="$OPENCODE_CONFIG.bak.$(date +%Y%m%d-%H%M%S)"
      cp "$OPENCODE_CONFIG" "$backup"
      log "Backed up opencode config to $backup"
      mv "$tmp" "$OPENCODE_CONFIG"
      log "Registered 'omlx' provider in $OPENCODE_CONFIG (model: $MODEL_ID @ ${CONTEXT_TOKENS} ctx)."
    fi
  fi
fi

# --- Step 4: start / attach the server ------------------------------------------

api_status() {
  # Prints the HTTP status of GET /models ("000" when nothing is listening).
  # shellcheck disable=SC2086 # auth_header may be empty; guarded expansion is bash-3.2 safe
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 ${auth_header[@]+"${auth_header[@]}"} "$BASE_URL/models" 2>/dev/null || true
}

api_is_up() {
  [[ "$(api_status)" == "200" ]]
}

wait_for_api() {
  local timeout_s="$1" elapsed=0 status
  log "Waiting for oMLX API at $BASE_URL (up to ${timeout_s}s) ..."
  while :; do
    status="$(api_status)"
    [[ "$status" == "200" ]] && break
    if [[ "$status" == "401" ]]; then
      warn "oMLX rejected the API key from $API_KEY_FILE (HTTP 401). Re-run bin/setup-omlx.sh to sync keys."
      return 1
    fi
    sleep 2; elapsed=$(( elapsed + 2 ))
    (( elapsed >= timeout_s )) && { warn "API did not come up in time."; return 1; }
  done
  log "API is up."
}

serve_flags=(
  --model-dir "$OMLX_HOME/models"
  --paged-ssd-cache-dir "$CACHE_DIR"
  --hot-cache-max-size "$HOT_CACHE_MAX_SIZE"
  --port "$PORT"
)
if [[ -n "$API_KEY" ]]; then
  serve_flags+=(--api-key "$API_KEY")
fi
if (( EXPOSE )); then
  serve_flags+=(--host 0.0.0.0)
fi

if [[ "$MODE" == "foreground" ]]; then
  # Foreground: enable oMLX's tiered KV cache so long OpenCode sessions keep
  # their prefix cached across requests AND restarts (SSD cold tier), with a
  # large in-memory hot tier. Best settings for a 256K agentic workload.
  mkdir -p "$CACHE_DIR"
  if (( EXPOSE )); then
    log "Serving in foreground on 0.0.0.0:$PORT (API-key auth; VMs/LAN can connect)."
  else
    log "Serving in foreground: SSD KV cache at $CACHE_DIR, hot cache $HOT_CACHE_MAX_SIZE."
  fi
  log "Stop with Ctrl-C."
  # shellcheck disable=SC2086 # serve_flags intentionally word-split
  exec omlx serve ${serve_flags[@]+"${serve_flags[@]}"}
elif (( EXPOSE )); then
  # Managed background server bound to all interfaces, tracked via pidfile.
  # (The brew service from `omlx start` is configured via settings.json, so
  # expose mode manages its own `omlx serve` process.)
  if api_is_up; then
    if (( model_settings_changed )); then
      warn "Model settings changed, but a server is already running on port $PORT."
      warn "Restart it to apply them: bin/run-qwen4.sh --stop (or: omlx stop), then re-run with --expose."
    fi
    log "oMLX API already responding on port $PORT with the stored API key — reusing it."
  elif [[ "$(api_status)" != "000" ]]; then
    die "Another oMLX server is already running on port $PORT and rejects the stored key. Stop it first: omlx stop"
  else
    mkdir -p "$CACHE_DIR" "$(dirname "$LOG_FILE")"
    log "Starting oMLX bound to 0.0.0.0:$PORT (API-key auth), log: $LOG_FILE ..."
    # shellcheck disable=SC2086 # serve_flags intentionally word-split
    nohup omlx serve ${serve_flags[@]+"${serve_flags[@]}"} > "$LOG_FILE" 2>&1 &
    echo $! > "$PID_FILE"
    wait_for_api 180 || {
      tail -n 20 "$LOG_FILE" >&2 || true
      die "oMLX did not become healthy. Log: $LOG_FILE"
    }
  fi
elif api_is_up; then
  if (( model_settings_changed )); then
    log "Model settings changed — restarting the oMLX service to apply them ..."
    omlx restart || die "omlx restart failed. Check ~/.omlx/logs/server.log"
    wait_for_api 180 || die "oMLX service did not become healthy after restart. Check ~/.omlx/logs/server.log"
  else
    log "oMLX API already responding on port $PORT — reusing it."
  fi
elif [[ "$(api_status)" == "401" ]]; then
  die "oMLX on port $PORT rejected the API key from $API_KEY_FILE. Re-run bin/setup-omlx.sh to sync keys."
else
  log "Starting oMLX as a background service ..."
  omlx start
  wait_for_api 180 || die "oMLX service did not become healthy. Check: omlx stop; omlx serve --model-dir '$OMLX_HOME/models'"
fi

# --- Step 5: verify + summary ----------------------------------------------------

log "Models served:"
# shellcheck disable=SC2086 # auth_header may be empty; guarded expansion is bash-3.2 safe
curl -sf ${auth_header[@]+"${auth_header[@]}"} "$BASE_URL/models" | jq -r '.data[]?.id // empty' 2>/dev/null || warn "Could not list models."

if (( DO_SMOKE )); then
  log "Smoke test: sending one chat completion (first request loads the model; may take a minute) ..."
  # shellcheck disable=SC2086 # auth_header may be empty; guarded expansion is bash-3.2 safe
  response="$(curl -sf --max-time 600 ${auth_header[@]+"${auth_header[@]}"} "$BASE_URL/chat/completions" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg model "$MODEL_ID" '{
          model: $model,
          max_tokens: 32,
          messages: [{ role: "user", content: "Reply with exactly one word: ready" }],
          chat_template_kwargs: { reasoning_effort: "off" }
        }')" || true)"
  content="$(printf '%s' "$response" | jq -r '.choices[0].message.content // empty' 2>/dev/null || true)"
  if [[ -n "$content" ]]; then
    log "Smoke test OK. Model replied: $content"
  else
    warn "Smoke test failed or timed out. Response: ${response:-<empty>}"
  fi
fi

lan_ip="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo "<this-mac-ip>")"

cat <<EOF

Done. Qwen4-35B-A3B ($MODEL_ID) is served by oMLX.

  API base (local): $BASE_URL   (OpenAI- and Anthropic-compatible)
  Admin dashboard:  http://localhost:$PORT/admin
  Model id:         $MODEL_ID
  MTP decoding:     $mtp_enabled
  Thinking budget:  $THINKING_BUDGET tokens (0 = unlimited)
  API key:          $API_KEY_FILE  (send as: Authorization: Bearer <key>)
EOF

if (( EXPOSE )); then
  cat <<EOF

  VM / LAN access:  http://$lan_ip:$PORT/v1
    - Requires the API key as a Bearer token:  cat $API_KEY_FILE
      e.g. curl -H "Authorization: Bearer \$(cat $API_KEY_FILE)" http://$lan_ip:$PORT/v1/models
    - Use the IP of the network your VM is attached to (bridged: this Mac's
      LAN IP; NAT/shared networks: the host-side gateway, e.g. en0 or the
      vmnet bridge address).
    - If nothing connects, check macOS System Settings -> Network -> Firewall
      and allow incoming connections for omlx/python.
    - Stop this server with: bin/run-qwen4.sh --stop
EOF
fi

cat <<EOF

Use it from OpenCode:
  opencode --model omlx/$MODEL_ID
  (or pick "Qwen4 35B-A3B ($MODEL_ID, local)" from the model picker)

Notes:
  - Context window advertised to opencode: $CONTEXT_TOKENS tokens
    (model supports 1M natively; raise CONTEXT_TOKENS to use more).
  - Daemon mode uses ~/.omlx/settings.json. For the SSD KV cache in daemon
    mode, enable it once in the admin dashboard, or run:
      omlx serve --model-dir "$OMLX_HOME/models" --paged-ssd-cache-dir "$CACHE_DIR"
    once to persist the setting, then \`omlx restart\`.
  - Tune reasoning effort ("xhigh"/"high"/"low"/"off") per model in the
    admin dashboard under model settings.
EOF
