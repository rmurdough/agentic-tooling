#!/usr/bin/env bash
#
# spark-run-qwen4.sh — Download Qwen4-35B-A3B (NVFP4, with MTP head) on an
# NVIDIA DGX Spark and serve it through vLLM, tuned for OpenCode with two
# users running sub-agents at a 512K context window.
#
# What it does:
#   1. Downloads GBNetwork/Qwen4-35B-A3B-NVFP4 (~41.3 GiB) into
#      ~/.spark-qwen4/models/ (skipped if already present; override with
#      MODEL_REPO / MODEL_REV).
#   2. (Re)creates the "qwen4" Docker container running vLLM with the
#      settings the DGX Spark community recipes measured as optimal on GB10:
#        - FP8 KV cache + FP8 indexer KV, GPU-resident PLE (n-gram) table
#          (~3.1M KV tokens — about 6x a full 512K request in flight)
#        - MTP speculative decoding with an NVFP4 draft head and dynamic
#          draft length (K=2 for 1-4 streams, K=1 for 5-16) — built for
#          sub-agent fan-out
#        - prefix caching on (sub-agents share long prompts), 8K prefill
#          chunks, async scheduling depth 3, 16 concurrent sequences
#        - container pinned to the Spark's 10 performance cores
#      The container restarts automatically (--restart unless-stopped).
#   3. Waits for the API (Bearer auth with ~/.spark-qwen4/api-key), then
#      reports the served model, KV pool size, and how to connect.
#
# Idempotent: safe to re-run. If the API is already up the running server
# is reused; otherwise the container is recreated. Downloads resume.
#
# Usage:
#   bin/spark-run-qwen4.sh                 download (if needed), start server
#   bin/spark-run-qwen4.sh --smoke         also send one test chat completion
#   bin/spark-run-qwen4.sh --stop          stop and remove the server container
#   bin/spark-run-qwen4.sh --logs          follow the container log
#   bin/spark-run-qwen4.sh --print-cmd     print the docker command, don't run it
#   bin/spark-run-qwen4.sh --no-download   skip the model download step
#   bin/spark-run-qwen4.sh --help          show this help
#
# Environment overrides:
#   SPARK_HOME          state directory (default: ~/.spark-qwen4)
#   MODEL_REPO          Hugging Face repo (default: GBNetwork/Qwen4-35B-A3B-NVFP4;
#                       v2 recalibrated on 524K tokens — the HisyamN/ name redirects here)
#   MODEL_REV           checkpoint revision to pin (default: latest)
#   IMAGE               vLLM container image (default: vllm/vllm-openai:qwen4-arm64-cu132)
#   CONTAINER_NAME      container name (default: qwen4)
#   PORT                API port (default: 8000)
#   SERVED_MODEL_NAME   model id the API advertises (default: Qwen4-35B-A3B)
#   CONTEXT_TOKENS      max model length (default: 524288 = 512K; the model is 1M native)
#   GPU_UTIL            vLLM memory budget fraction (default: 0.72, tested with the
#                       GPU-resident n-gram table; ~29 GiB host RAM stays free)
#   MAX_NUM_SEQS        concurrent sequences (default: 16 — two users plus sub-agents)
#   MAX_BATCHED_TOKENS  prefill chunk size (default: 8192; +17-24% cold prefill)
#   ASYNC_DEPTH         async scheduling depth (default: 3; 0 disables the flag)
#   MTP_TOKENS          MTP draft tokens (default: 2; 0 disables speculative decoding)
#   MTP_DYNAMIC         1 = K=2 for 1-4 streams, K=1 for 5-MAX_NUM_SEQS (default: 1)
#   DRAFT_HEAD_QUANT    draft lm_head quantization: nvfp4 | fp8 | none (default: nvfp4)
#   ENGRAM_OFFLOAD      n-gram table residency: gpu | cpu | disk (default: gpu)
#   PIN_PCORES          1 = pin the container to the Spark's P-cores (default: 1)
#   CPUSET_CPUS         P-core ids when pinning (default: 5-9,15-19)
#   FLASHINFER_AUTOTUNE 1 = kernel autotune on first start (cached in
#                       vllm-cache/ afterwards; measured-best throughput).
#                       0 adds --disable-flashinfer-autotune (what NVIDIA's
#                       and vLLM's official recipes use — faster first start)
#   EXTRA_VLLM_ARGS     extra vLLM server flags, word-split (default: none)
#   READY_TIMEOUT       seconds to wait for the API (default: 1800; first start
#                       compiles kernels and can take ~5 minutes)
#
# Prerequisite: bin/spark-setup-qwen4.sh

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,66p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Configuration -----------------------------------------------------------

SPARK_HOME="${SPARK_HOME:-$HOME/.spark-qwen4}"
MODEL_REPO="${MODEL_REPO:-GBNetwork/Qwen4-35B-A3B-NVFP4}"
MODEL_REV="${MODEL_REV:-}"
MODEL_DIR="$SPARK_HOME/models/${MODEL_REPO##*/}"
CACHE_DIR="$SPARK_HOME/vllm-cache"
API_KEY_FILE="$SPARK_HOME/api-key"
IMAGE="${IMAGE:-vllm/vllm-openai:qwen4-arm64-cu132}"
CONTAINER_NAME="${CONTAINER_NAME:-qwen4}"
PORT="${PORT:-8000}"
SERVED_MODEL_NAME="${SERVED_MODEL_NAME:-Qwen4-35B-A3B}"
CONTEXT_TOKENS="${CONTEXT_TOKENS:-524288}"          # 512K (model is 1M native)
GPU_UTIL="${GPU_UTIL:-0.72}"
MAX_NUM_SEQS="${MAX_NUM_SEQS:-16}"
MAX_BATCHED_TOKENS="${MAX_BATCHED_TOKENS:-8192}"
ASYNC_DEPTH="${ASYNC_DEPTH:-3}"
MTP_TOKENS="${MTP_TOKENS:-2}"
MTP_DYNAMIC="${MTP_DYNAMIC:-1}"
DRAFT_HEAD_QUANT="${DRAFT_HEAD_QUANT:-nvfp4}"
ENGRAM_OFFLOAD="${ENGRAM_OFFLOAD:-gpu}"
PIN_PCORES="${PIN_PCORES:-1}"
CPUSET_CPUS="${CPUSET_CPUS:-5-9,15-19}"
FLASHINFER_AUTOTUNE="${FLASHINFER_AUTOTUNE:-1}"
EXTRA_VLLM_ARGS="${EXTRA_VLLM_ARGS:-}"
READY_TIMEOUT="${READY_TIMEOUT:-1800}"

DO_DOWNLOAD=1
DO_SMOKE=0
DO_STOP=0
DO_LOGS=0
DO_PRINT_CMD=0

for arg in "$@"; do
  case "$arg" in
    --no-download)  DO_DOWNLOAD=0 ;;
    --smoke)        DO_SMOKE=1 ;;
    --stop)         DO_STOP=1 ;;
    --logs)         DO_LOGS=1 ;;
    --print-cmd)    DO_PRINT_CMD=1 ;;
    *) die "Unknown argument: $arg (see --help)" ;;
  esac
done

[[ "$(uname -s)" == "Linux" ]] || die "spark-run-qwen4.sh serves from an NVIDIA DGX Spark and must run on the Spark itself (Linux / DGX OS)."
command -v docker >/dev/null 2>&1 || die "Docker not found. Run bin/spark-setup-qwen4.sh first (DGX OS ships Docker; see its --help)."
docker info >/dev/null 2>&1 || die "Docker daemon not reachable. Start it (sudo systemctl start docker) or add your user to the docker group: sudo usermod -aG docker \$USER"
command -v curl >/dev/null 2>&1 || die "curl not found."

# --- API key -------------------------------------------------------------------
# Auth is on for every client, loopback included (repo convention). The key
# lives at ~/.spark-qwen4/api-key (mode 0600, created by bin/spark-setup-qwen4.sh).

[[ -s "$API_KEY_FILE" ]] || die "No API key at $API_KEY_FILE. Run bin/spark-setup-qwen4.sh first."
API_KEY="$(tr -d '[:space:]' < "$API_KEY_FILE")"

container_running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || echo false)" == "true" ]]
}

api_status() {
  # Prints the HTTP status of GET /v1/models ("000" when nothing is listening).
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
    -H "Authorization: Bearer $API_KEY" "http://127.0.0.1:$PORT/v1/models" 2>/dev/null || true
}

# --- --stop / --logs ------------------------------------------------------------

if (( DO_STOP )); then
  if docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    docker rm -f "$CONTAINER_NAME" >/dev/null
    log "Stopped and removed container '$CONTAINER_NAME'."
  else
    die "No container named '$CONTAINER_NAME'."
  fi
  exit 0
fi

if (( DO_LOGS )); then
  exec docker logs -f "$CONTAINER_NAME"
fi

# --- Step 1: model download ------------------------------------------------------

if (( DO_DOWNLOAD )); then
  if [[ -f "$MODEL_DIR/config.json" ]]; then
    log "Model already downloaded at $MODEL_DIR — skipping."
  else
    [[ -x "$SPARK_HOME/venv/bin/hf" ]] || die "HF CLI missing ($SPARK_HOME/venv/bin/hf). Run bin/spark-setup-qwen4.sh first."
    log "Downloading $MODEL_REPO -> $MODEL_DIR (~41.3 GiB; resumes if interrupted) ..."
    mkdir -p "$MODEL_DIR"
    rev_args=()
    [[ -n "$MODEL_REV" ]] && rev_args=(--revision "$MODEL_REV")
    "$SPARK_HOME/venv/bin/hf" download "$MODEL_REPO" ${rev_args[@]+"${rev_args[@]}"} --local-dir "$MODEL_DIR"
    [[ -f "$MODEL_DIR/config.json" ]] || die "Download finished but $MODEL_DIR/config.json is missing — the repo may be wrong. Set MODEL_REPO and re-run."
    log "Download complete."
  fi
else
  [[ -d "$MODEL_DIR" ]] || warn "Model directory $MODEL_DIR does not exist and --no-download was passed."
fi

# --- Step 2: server arguments ----------------------------------------------------
# Cross-checked against NVIDIA's official recipe (NVIDIA/local-ai-inference-recipes,
# models/qwen/qwen4-35b-a3b/dgx-spark/linux/vllm/128gb/nvfp4 — RadixArk
# checkpoint, 8 seqs, MTP K=3, marked experimental) and vLLM's (recipes.vllm.ai,
# dgx_spark_gb10/nvfp4 — RedHatAI checkpoint, NVFP4 KV on nightly images).
# Deliberate deltas, all measured on GB10 with this checkpoint on the stock
# image: 16 seqs (two users + sub-agents, not 8), dynamic MTP K=2->1 (not K=3
# — slower with the NVFP4 draft head), gpu-memory-utilization 0.72 (measured
# with the GPU-resident n-gram table), FP8 KV on the stock image (NVFP4 KV
# needs nightly builds). ~412 tok/s aggregate at 16 streams, 3.1M-token KV.

case "$DRAFT_HEAD_QUANT" in
  nvfp4|fp8) draft_quant_json=",\"draft_lm_head_quantization\":\"$DRAFT_HEAD_QUANT\"" ;;
  none)      draft_quant_json="" ;;
  *) die "Invalid DRAFT_HEAD_QUANT='$DRAFT_HEAD_QUANT' (expected: nvfp4, fp8, or none)" ;;
esac

spec_config=""
if (( MTP_TOKENS > 0 )); then
  dyn_json=""
  if (( MTP_DYNAMIC == 1 && MAX_NUM_SEQS >= 5 && MTP_TOKENS >= 2 )); then
    dyn_json=",\"num_speculative_tokens_per_batch_size\":[[1,4,$MTP_TOKENS],[5,$MAX_NUM_SEQS,1]]"
  fi
  spec_config="{\"method\":\"mtp\",\"num_speculative_tokens\":$MTP_TOKENS,\"index_share_for_mtp_iteration\":true$draft_quant_json$dyn_json}"
fi

engram_args=()
case "$ENGRAM_OFFLOAD" in
  gpu)  engram_args=(--engram-config '{"cpu_offload":false}') ;;
  cpu)  engram_args=() ;;
  disk) engram_args=(--engram-config '{"disk_offload":true}') ;;
  *) die "Invalid ENGRAM_OFFLOAD='$ENGRAM_OFFLOAD' (expected: gpu, cpu, or disk)" ;;
esac

docker_args=(
  run -d --name "$CONTAINER_NAME"
  --gpus all
  --ipc=host
  --network host
  --restart unless-stopped
  --log-opt max-size=50m --log-opt max-file=3
  --ulimit memlock=-1
  --ulimit stack=67108864
  -v "$MODEL_DIR":/models/qwen4:ro
  -v "$CACHE_DIR":/root/.cache
  -e VLLM_USE_RUST_FRONTEND=1
  -e SAFETENSORS_FAST_GPU=1
  -e VLLM_WORKER_MULTIPROC_METHOD=spawn
  -e "VLLM_API_KEY=$API_KEY"
)
if (( PIN_PCORES )) && (( "$(nproc 2>/dev/null || echo 0)" >= 20 )); then
  docker_args+=(--cpuset-cpus="$CPUSET_CPUS")
fi
docker_args+=("$IMAGE" /models/qwen4)

vllm_args=(
  --served-model-name "$SERVED_MODEL_NAME"
  --host 0.0.0.0
  --port "$PORT"
  --trust-remote-code
  --tokenizer-mode qwen4
  --quantization modelopt_mixed
  --enable-prefix-caching
  --enable-prompt-tokens-details
  --tensor-parallel-size 1
  --gpu-memory-utilization "$GPU_UTIL"
  --max-model-len "$CONTEXT_TOKENS"
  --max-num-seqs "$MAX_NUM_SEQS"
  --max-num-batched-tokens "$MAX_BATCHED_TOKENS"
  --kv-cache-dtype fp8
  --attention-config.indexer_kv_dtype fp8
  --enable-auto-tool-choice
  --tool-call-parser qwen4
  --reasoning-parser qwen4
)
(( ASYNC_DEPTH > 0 )) && vllm_args+=(--async-scheduling-depth "$ASYNC_DEPTH")
(( FLASHINFER_AUTOTUNE == 0 )) && vllm_args+=(--disable-flashinfer-autotune)
vllm_args+=(${engram_args[@]+"${engram_args[@]}"})
[[ -n "$spec_config" ]] && vllm_args+=(--speculative-config "$spec_config")
if [[ -n "$EXTRA_VLLM_ARGS" ]]; then
  read -r -a extra_arr <<< "$EXTRA_VLLM_ARGS"
  vllm_args+=(${extra_arr[@]+"${extra_arr[@]}"})
fi

docker_cmd=(docker ${docker_args[@]+"${docker_args[@]}"} ${vllm_args[@]+"${vllm_args[@]}"})

if (( DO_PRINT_CMD )); then
  printf '%q ' "${docker_cmd[@]}"; echo
  exit 0
fi

# --- Step 3: start (or reuse) the server ------------------------------------------

if [[ "$(api_status)" == "200" ]]; then
  log "API already responding on port $PORT with the stored key — reusing the running server."
  log "To apply changed settings: bin/spark-run-qwen4.sh --stop, then re-run."
elif docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
  warn "Container '$CONTAINER_NAME' exists but the API is not answering — recreating it."
  docker rm -f "$CONTAINER_NAME" >/dev/null
  # Give the old container's memory time to return before vLLM profiles the GPU.
  sleep 3
else
  mkdir -p "$CACHE_DIR"

  # Warning only: GPU_UTIL must fit MemTotal plus room for the engine; with the
  # n-gram table offloaded to host RAM (ENGRAM_OFFLOAD=cpu) it needs ~24 GiB more.
  if [[ -r /proc/meminfo ]]; then
    mem_total_gib="$(awk '/^MemTotal:/{print int($2/1048576)}' /proc/meminfo)"
    mem_avail_gib="$(awk '/^MemAvailable:/{print int($2/1048576)}' /proc/meminfo)"
    extra_gib=4
    [[ "$ENGRAM_OFFLOAD" == "cpu" ]] && extra_gib=24
    need_gib="$(awk -v t="$mem_total_gib" -v u="$GPU_UTIL" -v e="$extra_gib" 'BEGIN{print int(t*u)+e}')"
    if (( mem_avail_gib < need_gib )); then
      warn "Only ${mem_avail_gib} GiB of memory is available, but GPU_UTIL=$GPU_UTIL needs about ${need_gib} GiB."
      warn "Another model may be loaded: nvidia-smi --query-compute-apps=pid,used_memory --format=csv"
    fi
  fi

  log "Starting vLLM container '$CONTAINER_NAME' on 0.0.0.0:$PORT (first start ~5 min: model load + kernel JIT compile) ..."
  "${docker_cmd[@]}" >/dev/null
fi

# --- Step 4: wait for the API ------------------------------------------------------

log "Waiting for the API at http://127.0.0.1:$PORT/v1 (up to ${READY_TIMEOUT}s) ..."
elapsed=0
while :; do
  status="$(api_status)"
  [[ "$status" == "200" ]] && break
  if ! container_running && ! docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    die "Container '$CONTAINER_NAME' vanished. Check: docker ps -a"
  fi
  restarts="$(docker inspect -f '{{.RestartCount}}' "$CONTAINER_NAME" 2>/dev/null || echo 0)"
  if [[ "$restarts" != "0" ]]; then
    warn "Engine failed to start (restart count $restarts). Last 25 log lines:"
    docker logs --tail 25 "$CONTAINER_NAME" >&2 || true
    die "Server did not become healthy. Try lowering CONTEXT_TOKENS or GPU_UTIL, or check: docker logs -f $CONTAINER_NAME"
  fi
  sleep 5; elapsed=$(( elapsed + 5 ))
  (( elapsed >= READY_TIMEOUT )) && { warn "API did not come up in time."; die "Check: docker logs -f $CONTAINER_NAME"; }
done
log "API is up."

# --- Step 5: verify + summary --------------------------------------------------------

py="$SPARK_HOME/venv/bin/python"
[[ -x "$py" ]] || py="$(command -v python3 || true)"

log "Models served:"
curl -sf --max-time 10 -H "Authorization: Bearer $API_KEY" "http://127.0.0.1:$PORT/v1/models" 2>/dev/null \
  | "$py" -c 'import json,sys; [print(m.get("id","")) for m in json.load(sys.stdin).get("data",[])]' 2>/dev/null \
  || warn "Could not list models."

log "KV pool (from the server log):"
docker logs "$CONTAINER_NAME" 2>&1 | grep -iE "GPU KV cache size|Maximum concurrency|Available KV cache" | tail -3 || true

if (( DO_SMOKE )); then
  log "Smoke test: sending one chat completion (first request may take a minute) ..."
  payload="$(printf '{"model":"%s","max_tokens":32,"messages":[{"role":"user","content":"Reply with exactly one word: ready"}],"chat_template_kwargs":{"reasoning_effort":"none"}}' "$SERVED_MODEL_NAME")"
  response="$(curl -sf --max-time 600 -H "Authorization: Bearer $API_KEY" -H "Content-Type: application/json" \
    "http://127.0.0.1:$PORT/chat/completions" -d "$payload" || true)"
  content="$(printf '%s' "$response" | "$py" -c 'import json,sys; print(json.load(sys.stdin)["choices"][0]["message"].get("content") or "")' 2>/dev/null || true)"
  if [[ -n "$content" ]]; then
    log "Smoke test OK. Model replied: $content"
  else
    warn "Smoke test failed or timed out. Response: ${response:-<empty>}"
  fi
fi

lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$lan_ip" ]] || lan_ip="<spark-ip>"

cat <<EOF

Done. Qwen4-35B-A3B ($SERVED_MODEL_NAME) is served by vLLM on the Spark.

  API base:        http://$lan_ip:$PORT/v1   (OpenAI-compatible)
  Model id:        $SERVED_MODEL_NAME
  Context:         $CONTEXT_TOKENS tokens
  KV dtype:        fp8 (+ fp8 indexer KV), prefix caching on
  MTP decoding:    $(( MTP_TOKENS > 0 )) (draft head: $DRAFT_HEAD_QUANT, dynamic: $MTP_DYNAMIC)
  API key:         $API_KEY_FILE  (send as: Authorization: Bearer <key>)

Connect OpenCode (on each user machine):
  1. Copy the shared key from the Spark:
       scp <user>@<spark>:$API_KEY_FILE ~/.spark-qwen4/api-key && chmod 600 ~/.spark-qwen4/api-key
  2. In this repo:  bin/wire-opencode-spark.sh --host $lan_ip
  3. Then:          opencode --model spark/$SERVED_MODEL_NAME

Manage:
  Stop:    bin/spark-run-qwen4.sh --stop
  Logs:    bin/spark-run-qwen4.sh --logs   (or: docker logs -f $CONTAINER_NAME)
  Monitor: bin/spark-setup-monitoring.sh   (Prometheus + Grafana web UI)
  Tuning:  re-run with env overrides, e.g.  CONTEXT_TOKENS=262144 GPU_UTIL=0.85 bin/spark-run-qwen4.sh --stop && bin/spark-run-qwen4.sh
EOF