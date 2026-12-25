#!/usr/bin/env bash
#
# run-qwen4.sh — Download Qwen4-35B-A3B (4-bit MLX) and serve it through oMLX,
# tuned for OpenCode with a 256K context window.
#
# What it does:
#   1. Downloads mlx-community/Qwen4-35B-A3B-4bit into ~/.omlx/models/
#      (skipped if already present; override with MODEL_REPO).
#   2. Starts the oMLX server:
#        - default:      background service via `omlx start` (localhost only)
#        - --foreground: `omlx serve` attached to this terminal with
#                        long-context optimizations (paged SSD KV cache +
#                        hot cache tier)
#        - --expose:     also binds 0.0.0.0 so VMs/LAN machines can connect;
#                        oMLX requires API-key auth for non-loopback binds,
#                        so a key is generated once at ~/.omlx/api-key
#                        (mode 0600) and reused on later runs
#   3. Registers an "omlx" provider in ~/.config/opencode/opencode.json
#      (backed up first, merged with jq, idempotent) with the model exposed
#      at a 256K context window.
#   4. Waits for the API and prints how to use it from OpenCode and VMs.
#
# Usage:
#   bin/run-qwen4.sh                  download (if needed), start server, wire up opencode
#   bin/run-qwen4.sh --expose         accept connections from VMs/LAN (0.0.0.0 + API key)
#   bin/run-qwen4.sh --foreground     run `omlx serve` attached to this terminal
#   bin/run-qwen4.sh --smoke          additionally send one test chat completion
#   bin/run-qwen4.sh --no-opencode    skip the opencode.json merge
#   bin/run-qwen4.sh --no-download    skip the model download step
#   bin/run-qwen4.sh --stop           stop the script-managed background server (--expose)
#   bin/run-qwen4.sh --help           show this help
#
# Environment overrides:
#   MODEL_REPO         Hugging Face repo to download (default: mlx-community/Qwen4-35B-A3B-4bit)
#   CONTEXT_TOKENS     context window advertised to opencode (default: 262144 = 256K)
#   PORT               oMLX API port (default: 8000)
#   HOT_CACHE_MAX_SIZE in-memory KV hot-cache size, foreground/expose mode (default: 25%)
#   PROVIDER_BASE_URL  API base URL written into the opencode config
#                      (default: http://localhost:$PORT/v1; set to this Mac's LAN IP
#                      if opencode itself runs inside a VM)
#
# Prerequisite: bin/setup-omlx.sh

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Configuration -----------------------------------------------------------

MODEL_REPO="${MODEL_REPO:-mlx-community/Qwen4-35B-A3B-4bit}"
MODEL_ID="Qwen4-35B-A3B-4bit"            # directory name under models dir == oMLX model id
OMLX_HOME="${OMLX_HOME:-$HOME/.omlx}"
MODEL_DIR="$OMLX_HOME/models/$MODEL_ID"
CACHE_DIR="$OMLX_HOME/cache"
API_KEY_FILE="$OMLX_HOME/api-key"                  # used when --expose (non-loopback bind)
PID_FILE="$OMLX_HOME/omlx-serve.pid"               # script-managed background server
LOG_FILE="$OMLX_HOME/logs/omlx-serve.log"
PORT="${PORT:-8000}"
BASE_URL="http://localhost:$PORT/v1"
PROVIDER_BASE_URL="${PROVIDER_BASE_URL:-$BASE_URL}" # written into opencode config
CONTEXT_TOKENS="${CONTEXT_TOKENS:-262144}"   # 256K
OUTPUT_TOKENS=32768
INPUT_TOKENS=$(( CONTEXT_TOKENS - OUTPUT_TOKENS ))
HOT_CACHE_MAX_SIZE="${HOT_CACHE_MAX_SIZE:-25%}"  # of unified memory, foreground/expose mode

MODE="daemon"        # daemon | foreground
EXPOSE=0             # bind 0.0.0.0 with API-key auth (--expose)
DO_DOWNLOAD=1
DO_OPENCODE=1
DO_SMOKE=0
DO_STOP=0

for arg in "$@"; do
  case "$arg" in
    --foreground|-f) MODE="foreground" ;;
    --daemon)        MODE="daemon" ;;
    --expose)        EXPOSE=1 ;;
    --no-download)   DO_DOWNLOAD=0 ;;
    --no-opencode)   DO_OPENCODE=0 ;;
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

# --- API key for non-loopback binds ----------------------------------------------
# oMLX refuses to bind a non-loopback host without an API key. Generate once,
# store 0600, reuse on later runs.

API_KEY=""
if (( EXPOSE )); then
  mkdir -p "$OMLX_HOME"
  if [[ -s "$API_KEY_FILE" ]]; then
    API_KEY="$(cat "$API_KEY_FILE")"
  else
    if command -v openssl >/dev/null 2>&1; then
      API_KEY="$(openssl rand -hex 32)"
    else
      API_KEY="$(uuidgen | tr -d '-')$(uuidgen | tr -d '-')"
    fi
    umask 077
    printf '%s' "$API_KEY" > "$API_KEY_FILE"
    log "Generated oMLX API key -> $API_KEY_FILE (mode 0600). VMs need it as a Bearer token."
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
    log "Downloading $MODEL_REPO -> $MODEL_DIR (several GB; resumes if interrupted) ..."
    mkdir -p "$MODEL_DIR"
    "${hf_cmd[@]}" download "$MODEL_REPO" --local-dir "$MODEL_DIR"
    log "Download complete."
  fi
else
  [[ -d "$MODEL_DIR" ]] || warn "Model directory $MODEL_DIR does not exist and --no-download was passed."
fi

# --- Step 2: opencode provider config ------------------------------------------

OPENCODE_CONFIG="$HOME/.config/opencode/opencode.json"
if (( DO_OPENCODE )); then
  if ! command -v jq >/dev/null 2>&1; then
    warn "jq not found — skipping opencode config merge."
    warn "Add the 'omlx' provider to $OPENCODE_CONFIG manually (see --help / README)."
  elif [[ ! -f "$OPENCODE_CONFIG" ]]; then
    warn "No opencode config at $OPENCODE_CONFIG — skipping merge."
  else
    backup="$OPENCODE_CONFIG.bak.$(date +%Y%m%d-%H%M%S)"
    cp "$OPENCODE_CONFIG" "$backup"
    log "Backed up opencode config to $backup"

    provider_block="$(jq -n \
      --arg baseURL "$PROVIDER_BASE_URL" \
      --arg modelId "$MODEL_ID" \
      --argjson context "$CONTEXT_TOKENS" \
      --argjson input "$INPUT_TOKENS" \
      --argjson output "$OUTPUT_TOKENS" '{
        package: "@opencode/ai/providers/openai-compatible",
        name: "oMLX (local)",
        settings: { baseURL: $baseURL },
        models: {
          ($modelId): {
            name: "Qwen4 35B-A3B 4bit (local)",
            limit: { context: $context, input: $input, output: $output },
            capabilities: { input: ["text", "image"], output: ["text"], tools: true }
          }
        }
      }')"

    tmp="$(mktemp)"
    jq --argjson block "$provider_block" '.providers //= {} | .providers.omlx = $block' \
      "$OPENCODE_CONFIG" > "$tmp" && mv "$tmp" "$OPENCODE_CONFIG"
    log "Registered 'omlx' provider in $OPENCODE_CONFIG (model: $MODEL_ID @ ${CONTEXT_TOKENS} ctx)."
  fi
fi

# --- Step 3: start / attach the server ------------------------------------------

api_is_up() {
  # shellcheck disable=SC2086 # auth_header may be empty; guarded expansion is bash-3.2 safe
  curl -sf --max-time 3 ${auth_header[@]+"${auth_header[@]}"} "$BASE_URL/models" >/dev/null 2>&1
}

wait_for_api() {
  local timeout_s="$1" elapsed=0
  log "Waiting for oMLX API at $BASE_URL (up to ${timeout_s}s) ..."
  until api_is_up; do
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
if (( EXPOSE )); then
  serve_flags+=(--host 0.0.0.0 --api-key "$API_KEY")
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
  # (The brew service from `omlx start` runs zero-config localhost-only, so
  # expose mode manages its own `omlx serve` process.)
  if api_is_up; then
    log "oMLX API already responding on port $PORT with the stored API key — reusing it."
  elif curl -sf --max-time 3 "$BASE_URL/models" >/dev/null 2>&1; then
    die "A localhost-only oMLX server (no API key) is already running on port $PORT. Stop it first: omlx stop"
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
  log "oMLX API already responding on port $PORT — reusing it."
else
  log "Starting oMLX as a background service ..."
  omlx start
  wait_for_api 180 || die "oMLX service did not become healthy. Check: omlx stop; omlx serve --model-dir '$OMLX_HOME/models'"
fi

# --- Step 4: verify + summary ----------------------------------------------------

log "Models served:"
# shellcheck disable=SC2086 # auth_header may be empty; guarded expansion is bash-3.2 safe
curl -sf ${auth_header[@]+"${auth_header[@]}"} "$BASE_URL/models" | jq -r '.data[]?.id // empty' 2>/dev/null || warn "Could not list models."

if (( DO_SMOKE )); then
  log "Smoke test: sending one chat completion (first request loads the model; may take a minute) ..."
  response="$(curl -sf --max-time 600 ${auth_header[@]+"${auth_header[@]}"} "$BASE_URL/chat/completions" \
    -H "Content-Type: application/json" \
    -d "$(jq -n --arg model "$MODEL_ID" '{
          model: $model,
          max_tokens: 32,
          messages: [{ role: "user", content: "Reply with exactly one word: ready" }]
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

Done. Qwen4-35B-A3B (4-bit) is served by oMLX.

  API base (local): $BASE_URL   (OpenAI- and Anthropic-compatible)
  Admin dashboard:  http://localhost:$PORT/admin
  Model id:         $MODEL_ID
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
  (or pick "Qwen4 35B-A3B 4bit (local)" from the model picker)

Notes:
  - Context window advertised to opencode: $CONTEXT_TOKENS tokens
    (model supports 1M natively; raise CONTEXT_TOKENS to use more).
  - Daemon mode runs with oMLX zero-config defaults. For the SSD KV cache in
    daemon mode, enable it once in the admin dashboard, or run:
      omlx serve --model-dir "$OMLX_HOME/models" --paged-ssd-cache-dir "$CACHE_DIR"
    once to persist the setting, then \`omlx restart\`.
  - Tune reasoning effort ("xhigh"/"high"/"low"/"off") per model in the
    admin dashboard under model settings.
EOF