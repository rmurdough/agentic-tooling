#!/usr/bin/env bash
#
# spark-setup-qwen4.sh — One-time setup of an NVIDIA DGX Spark (GB10) to serve
# Qwen4-35B-A3B NVFP4 through vLLM for OpenCode (see bin/spark-run-qwen4.sh
# and bin/wire-opencode-spark.sh).
#
# What it does:
#   1. Preflight checks (Linux, NVIDIA driver via nvidia-smi, Docker daemon,
#      free disk, python3).
#   2. Creates the state directory ~/.spark-qwen4 (models, logs, vLLM cache)
#      and a virtualenv holding the Hugging Face CLI for model downloads.
#   3. Generates (or adopts) a shared API key at ~/.spark-qwen4/api-key
#      (mode 0600). Every client — loopback included — must send it as a
#      Bearer token; spark-run-qwen4.sh and the wire script read it.
#   4. Pulls the vLLM container image if not present.
#
# Idempotent: safe to re-run. Existing directories, keys, and images are
# reused; only missing pieces are installed. Nothing is installed
# system-wide. To update the image: docker pull <IMAGE>, then re-run
# bin/spark-run-qwen4.sh --stop && bin/spark-run-qwen4.sh.
#
# Usage:
#   bin/spark-setup-qwen4.sh            run this on the DGX Spark itself
#   bin/spark-setup-qwen4.sh --help     show this help
#
# Environment overrides:
#   SPARK_HOME     state directory (default: ~/.spark-qwen4)
#   IMAGE          vLLM container image (default: vllm/vllm-openai:qwen4-arm64-cu132)
#   MIN_DISK_GIB   minimum free disk before proceeding (default: 70)
#
# Prerequisites: DGX OS (or any Linux with the NVIDIA driver + Docker);
# both ship with DGX Spark.
#
# Next steps: bin/spark-run-qwen4.sh (serve), then bin/spark-setup-monitoring.sh (optional dashboard)

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi
[[ $# -eq 0 ]] || { printf '\033[1;31merror:\033[0m Unknown argument: %s (see --help)\n' "$1" >&2; exit 1; }

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

SPARK_HOME="${SPARK_HOME:-$HOME/.spark-qwen4}"
IMAGE="${IMAGE:-vllm/vllm-openai:qwen4-arm64-cu132}"
MIN_DISK_GIB="${MIN_DISK_GIB:-70}"

# --- Preflight ---------------------------------------------------------------

[[ "$(uname -s)" == "Linux" ]] || die "spark-setup-qwen4.sh configures an NVIDIA DGX Spark and must run on the Spark itself (Linux / DGX OS), not on macOS. On a Mac use bin/setup-omlx.sh instead."
[[ "$(uname -m)" == "aarch64" ]] || warn "Not running on aarch64 — this toolchain is tested on DGX Spark (GB10). Continuing, but behavior on other hardware is not guaranteed."

command -v nvidia-smi >/dev/null 2>&1 || die "nvidia-smi not found — the NVIDIA driver is not visible. On DGX Spark it is preinstalled; on other Linux hosts install the driver first."
nvidia-smi -L >/dev/null 2>&1 || die "nvidia-smi failed — cannot see the GPU. On DGX Spark it should list the GB10; check the driver."

command -v docker >/dev/null 2>&1 || die "Docker not found. DGX OS ships Docker preinstalled; on other hosts install Docker with the NVIDIA container runtime first."
docker info >/dev/null 2>&1 || die "Docker daemon not reachable. Start it (sudo systemctl start docker), or add your user to the docker group and log in again: sudo usermod -aG docker \$USER"

command -v python3 >/dev/null 2>&1 || die "python3 not found — install it (sudo apt install python3) and re-run."

# Free disk on the filesystem that will hold the model (~41.3 GiB) + image + caches.
mkdir -p "$SPARK_HOME"
free_gib="$(df -BG --output=avail "$SPARK_HOME" 2>/dev/null | tail -1 | tr -dc '0-9' || true)"
if [[ -z "$free_gib" ]]; then
  warn "Could not determine free disk space (df); skipping the disk check."
elif (( free_gib < MIN_DISK_GIB )); then
  die "Only ${free_gib} GiB free on $SPARK_HOME; need >= ${MIN_DISK_GIB} GiB (model ~41.3 GiB + container image + JIT cache). Free space, or point SPARK_HOME at a larger filesystem."
fi

# --- State directories + HF CLI venv ------------------------------------------

log "Ensuring directories under $SPARK_HOME ..."
mkdir -p "$SPARK_HOME/models" "$SPARK_HOME/logs" "$SPARK_HOME/vllm-cache"

if [[ -x "$SPARK_HOME/venv/bin/hf" ]]; then
  log "Hugging Face CLI already present in $SPARK_HOME/venv — skipping."
else
  log "Creating venv and installing the Hugging Face CLI (about a minute) ..."
  python3 -m venv "$SPARK_HOME/venv" \
    || die "python3 -m venv failed. On Ubuntu/DGX OS install its support package first: sudo apt install python3-venv"
  "$SPARK_HOME/venv/bin/pip" install --quiet --upgrade pip
  "$SPARK_HOME/venv/bin/pip" install --quiet --upgrade "huggingface_hub[cli]"
  [[ -x "$SPARK_HOME/venv/bin/hf" ]] || die "venv created but the 'hf' CLI is missing; check $SPARK_HOME/venv/bin/pip list and re-run."
  log "Installed: $SPARK_HOME/venv/bin/hf"
fi

# --- Shared API key -------------------------------------------------------------
# One key for every client (Spark loopback included). The vLLM container reads
# it via VLLM_API_KEY; OpenCode sends it as a Bearer token.

API_KEY_FILE="$SPARK_HOME/api-key"
file_key=""
[[ -s "$API_KEY_FILE" ]] && file_key="$(tr -d '[:space:]' < "$API_KEY_FILE")"

if [[ -n "$file_key" ]]; then
  api_key="$file_key"
  (( ${#api_key} >= 32 )) || warn "The existing API key is short (${#api_key} chars). To rotate: delete $API_KEY_FILE, re-run this script, then bin/spark-run-qwen4.sh --stop && bin/spark-run-qwen4.sh."
else
  if command -v openssl >/dev/null 2>&1; then
    api_key="$(openssl rand -hex 32)"
  else
    api_key="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  fi
  log "Generated a new API key."
fi

if [[ "$file_key" != "$api_key" ]]; then
  ( umask 077; printf '%s' "$api_key" > "$API_KEY_FILE" )
  log "Wrote API key -> $API_KEY_FILE (mode 0600)."
else
  chmod 600 "$API_KEY_FILE"
  log "API key already present at $API_KEY_FILE — reusing it."
fi

# --- Container image -----------------------------------------------------------

if docker image inspect "$IMAGE" >/dev/null 2>&1; then
  log "Container image $IMAGE already present — skipping pull."
else
  log "Pulling $IMAGE (several GB; one-time) ..."
  docker pull "$IMAGE" || die "docker pull $IMAGE failed. Check network / registry access and re-run."
fi

log "Done. The Spark is ready to serve Qwen4."
cat <<EOF

Next steps:
  1. Download the model and start the server:  bin/spark-run-qwen4.sh
  2. Wire up OpenCode on each user machine:    bin/wire-opencode-spark.sh --host <spark-address>
     Each user copies the shared API key first:
       scp <user>@<spark>:~/.spark-qwen4/api-key ~/.spark-qwen4/api-key
       chmod 600 ~/.spark-qwen4/api-key
  3. Stop the server:   bin/spark-run-qwen4.sh --stop
     Follow its log:    docker logs -f qwen4

  Optional:  token-stats dashboard (Prometheus + Grafana):
             bin/spark-setup-monitoring.sh
EOF