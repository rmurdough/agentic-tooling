#!/usr/bin/env bash
#
# spark-setup-hermes.sh — Run Nous Research's Hermes Agent as an always-on
# server on an NVIDIA DGX Spark, serving the local Qwen4 vLLM model and
# reachable from phone/laptop clients via Tailscale Serve + Nous Portal
# OAuth. One invocation sets up ONE Hermes instance (container) from the
# official image (nousresearch/hermes-agent). To serve a second person,
# run the script again with that person's HERMES_NAME / HERMES_DATA_DIR /
# WEBAPP_PORT / HERMES_SERVE_PORT — each instance gets its own data
# directory, webapp port, Nous sign-in, and Tailscale Serve route, and
# --restart unless-stopped brings every instance back at boot. The
# container is the isolation boundary between people.
#
# What it does:
#   1. Preflight: Linux/DGX OS check, docker + a responsive daemon, curl,
#      the vLLM API key from bin/spark-setup-qwen4.sh, and a probe of the
#      local vLLM (a warning, not fatal, when the server is not running
#      yet).
#   2. Pulls HERMES_IMAGE when it is not present locally.
#   3. Sets up the one instance: creates the data dir; refuses to start
#      when the webapp port is already taken (a leftover host-installed
#      gateway would collide); runs the container (host networking,
#      restart-unless-stopped, HERMES_UID/GID matched to the data-dir
#      owner); points the model slot at the local vLLM (model id
#      cross-checked against the live /v1/models, API key from
#      $SPARK_HOME/api-key), the webapp at the right bind/port, and the
#      reasoning-effort tuning knobs; signs in to Nous via the device-code
#      flow (whoever completes it in a browser becomes this instance's
#      sign-in account); exposes the
#      webapp — tailscale mode: a Tailscale Serve HTTPS port
#      (HERMES_SERVE_PORT; 443 gives the portless URL the Mobile app
#      documents) then 'hermes webapp register --public-url'; direct mode:
#      'hermes webapp register --lan'; and restarts the container when
#      anything changed. The webapp renderer is baked into the image, so
#      there is nothing to build.
#   4. Prints a summary with the exact phone/laptop connection steps.
#
# Two people, one Spark: run the script once per person, overriding the
# instance parameters for the second run, e.g.
#   bin/spark-setup-hermes.sh                                    # you
#   HERMES_NAME=hermes-guest HERMES_DATA_DIR=~/.hermes-guest \
#   WEBAPP_PORT=9121 HERMES_SERVE_PORT=9441 bin/spark-setup-hermes.sh
#
# Idempotent: safe to re-run. An already-configured instance is a strict
# no-op (no pull, no container churn, no config writes, no sign-in re-runs,
# no restarts). Data lives in the mounted dir (HERMES_DATA_DIR) — the image
# is stateless and can be upgraded by pulling + recreating.
#
# Usage:
#   bin/spark-setup-hermes.sh                            set up one instance (tailscale mode)
#   bin/spark-setup-hermes.sh --remote-access direct     tailnet/LAN plain HTTP instead
#   bin/spark-setup-hermes.sh --stop                     stop this instance (data kept)
#   bin/spark-setup-hermes.sh --help                     show this help
#
# Environment overrides — instance-specific (set these per run to add a
# person; all four must differ between instances):
#   HERMES_NAME                container name (default: hermes)
#   HERMES_DATA_DIR             data dir, mounted at /opt/data
#                              (default: ~/.hermes)
#   WEBAPP_PORT                 webapp port (default: 9120)
#   HERMES_SERVE_PORT          Tailscale Serve HTTPS port (default: 9440;
#                              443 gives the portless URL)
# Environment overrides — shared across instances:
#   SPARK_HOME                 state dir of the Qwen4 track (default:
#                              ~/.spark-qwen4)
#   VLLM_PORT                  Qwen4 vLLM API port (default: 8000 — must
#                              match bin/spark-run-qwen4.sh's PORT)
#   HERMES_MODEL               model id to configure when /v1/models
#                              cannot be probed (default: Qwen4-35B-A3B)
#   API_KEY_FILE               vLLM API key file (default:
#                              $SPARK_HOME/api-key)
#   HERMES_IMAGE               container image (default:
#                              nousresearch/hermes-agent:stable)
#   REMOTE_ACCESS               tailscale | direct (default: tailscale;
#                              same value as --remote-access)
#   HERMES_REASONING_EFFORT      agent.reasoning_effort written into the
#                              instance config (default: low — the Qwen4
#                              template's high default spends tens of
#                              seconds thinking per turn on a local
#                              model). Only none|low|high|xhigh are
#                              accepted (Hermes' minimal/medium/max/
#                              ultra are rejected by the Qwen4 chat
#                              template); empty = leave the key unmanaged.
#   HERMES_AUX_COMPRESSION_EFFORT  reasoning_effort for the context-
#                              compression side task (default: low; same
#                              accepted values; empty = unmanaged)
#   HERMES_AUX_VISION_EFFORT    reasoning_effort for the vision side task
#                              (default: none; same accepted values;
#                              empty = unmanaged)
#   (v1.1.2 note: hermes-agent:stable's CLI prints a cosmetic "not a
#    recognized config key" notice for agent.reasoning_effort — its
#    recognition registry lags the runtime, which does read the key
#    (hermes_constants.py resolve_reasoning_config, every surface).
#    Registered on main; the notice goes away with the next stable.
#    The auxiliary keys are schema-seeded and never warn.)
#
# Prerequisite: run bin/spark-setup-qwen4.sh first (API key) and have
# Docker running on the Spark (DGX OS ships it); for the default mode,
# Tailscale installed + signed in on the Spark
# (curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up);
# plus a free Nous account per person (no subscription needed for
# self-hosted).
#
# Migration note: this replaces the host-installed Hermes gateway. If a
# host install is still running it owns the webapp port and this script
# refuses to collide with it — stop it first (hermes gateway stop -y, then
# hermes gateway uninstall, plus loginctl disable-linger $USER if you
# enabled linger), then re-run. The default data dir is ~/.hermes (the same
# dir a host install uses); for a clean reset, remove it first. If an old
# host-era Tailscale Serve route exists (443 -> 9120), remove it:
# 'tailscale serve status' to inspect, then 'tailscale serve --https=443
# off'.
#
# Upgrade note: HERMES_IMAGE is a mutable tag. To upgrade: docker pull
# $HERMES_IMAGE, docker rm -f the containers, then re-run this script once
# per instance (the data dirs are kept and re-used).

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,116p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
# ":NNNN" for a non-default HTTPS serve port; empty for 443, which is the
# implicit default (and the portless URL form the Mobile app documents).
url_suffix() { if [[ "$1" != "443" ]]; then printf ':%s' "$1"; fi; }

# --- Configuration -----------------------------------------------------------

SPARK_HOME="${SPARK_HOME:-$HOME/.spark-qwen4}"
VLLM_PORT="${VLLM_PORT:-8000}"
HERMES_MODEL="${HERMES_MODEL:-Qwen4-35B-A3B}"
API_KEY_FILE="${API_KEY_FILE:-$SPARK_HOME/api-key}"
HERMES_IMAGE="${HERMES_IMAGE:-nousresearch/hermes-agent:stable}"
# Instance-specific parameters — override these per run to add a person.
HERMES_NAME="${HERMES_NAME:-hermes}"
HERMES_DATA_DIR="${HERMES_DATA_DIR:-$HOME/.hermes}"
WEBAPP_PORT="${WEBAPP_PORT:-9120}"
HERMES_SERVE_PORT="${HERMES_SERVE_PORT:-9440}"
REMOTE_ACCESS="${REMOTE_ACCESS:-tailscale}"
# Reasoning-effort tuning (Qwen4 speed levers), shared across instances.
# Unset-only defaults (${VAR-default}, no colon): an explicit empty value
# is kept and means "do not manage this key" (the script never writes it).
HERMES_REASONING_EFFORT="${HERMES_REASONING_EFFORT-low}"
HERMES_AUX_COMPRESSION_EFFORT="${HERMES_AUX_COMPRESSION_EFFORT-low}"
HERMES_AUX_VISION_EFFORT="${HERMES_AUX_VISION_EFFORT-none}"
DO_STOP=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stop) DO_STOP=1; shift ;;
    --remote-access)
      [[ $# -ge 2 ]] || die "--remote-access requires a value: tailscale or direct."
      case "$2" in
        tailscale|direct) REMOTE_ACCESS="$2"; shift 2 ;;
        *) die "Invalid value for --remote-access: '$2' (expected: tailscale or direct)." ;;
      esac ;;
    *) die "Unknown argument: $1 (see --help)" ;;
  esac
done

# Validate the mode regardless of its source (flag or env) — a typo must die,
# never silently fall through to direct mode.
case "$REMOTE_ACCESS" in
  tailscale|direct) ;;
  *) die "Invalid REMOTE_ACCESS value: '$REMOTE_ACCESS' (expected: tailscale or direct — set --remote-access or REMOTE_ACCESS; see --help)." ;;
esac

# The Qwen4 chat template accepts only none|low|high|xhigh — Hermes' wider
# set (minimal/medium/max/ultra) is rejected by vLLM. Die on a typo before
# any docker interaction; empty means "do not manage this key".
for var in HERMES_REASONING_EFFORT HERMES_AUX_COMPRESSION_EFFORT HERMES_AUX_VISION_EFFORT; do
  case "${!var}" in
    ""|none|low|high|xhigh) ;;
    *) die "Invalid ${var} value: '${!var}' — the Qwen4 chat template accepts only none|low|high|xhigh (Hermes' minimal/medium/max/ultra are rejected by vLLM); empty means do not manage this key." ;;
  esac
done

for var in VLLM_PORT WEBAPP_PORT HERMES_SERVE_PORT; do
  [[ "${!var}" =~ ^[0-9]+$ ]] || die "$var must be a number (got '${!var}')."
done
# Host networking: the webapp listener and the Tailscale Serve listener
# share one port space and must not collide with each other.
[[ "$WEBAPP_PORT" != "$HERMES_SERVE_PORT" ]] \
  || die "WEBAPP_PORT and HERMES_SERVE_PORT must differ — host networking shares one port space."

# --- Preflight ------------------------------------------------------------------

[[ "$(uname -s)" == "Linux" ]] || die "spark-setup-hermes.sh runs the Hermes Agent containers on the Spark itself and must run on the Spark (Linux / DGX OS), not on macOS."
[[ "$(uname -m)" == "aarch64" ]] || warn "Not running on aarch64 — this toolchain is tested on DGX Spark (GB10). Continuing, but behavior on other hardware is not guaranteed."

command -v docker >/dev/null 2>&1 \
  || die "docker not found. DGX OS ships Docker; on other hosts install it first (https://docs.docker.com/engine/install/)."
docker info >/dev/null 2>&1 \
  || die "Docker daemon not responding ('docker info' failed) — start it (e.g. sudo systemctl start docker) and re-run."

if (( DO_STOP )); then
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$HERMES_NAME"; then
    log "Stopping Hermes container $HERMES_NAME (data directory is kept) ..."
    docker stop "$HERMES_NAME"
    log "Done. Start it again with: bin/spark-setup-hermes.sh"
  else
    log "No Hermes container named $HERMES_NAME found — nothing to stop."
  fi
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl not found."

[[ -s "$API_KEY_FILE" ]] || die "API key not found at $API_KEY_FILE. Run bin/spark-setup-qwen4.sh on the Spark first."
API_KEY="$(tr -d '[:space:]' < "$API_KEY_FILE")"

# vLLM probe — warn-only: the server can be started later with
# bin/spark-run-qwen4.sh and the setup stays valid.
vllm_status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
  -H "Authorization: Bearer $API_KEY" "http://127.0.0.1:$VLLM_PORT/v1/models" 2>/dev/null || true)"
VLLM_UP=0
if [[ "$vllm_status" == "200" ]]; then
  VLLM_UP=1
else
  warn "vLLM not responding on port $VLLM_PORT — continuing; start it with bin/spark-run-qwen4.sh."
fi

# Model id: probe the live /v1/models when vLLM is up; fall back to HERMES_MODEL.
MODEL_ID="$HERMES_MODEL"
if (( VLLM_UP )); then
  py="$SPARK_HOME/venv/bin/python"
  [[ -x "$py" ]] || py="$(command -v python3 || true)"
  probed_id="$(curl -sf --max-time 10 -H "Authorization: Bearer $API_KEY" "http://127.0.0.1:$VLLM_PORT/v1/models" 2>/dev/null \
    | "$py" -c 'import json,sys; print(json.load(sys.stdin).get("data",[{}])[0].get("id",""))' 2>/dev/null || true)"
  if [[ -n "$probed_id" && "$probed_id" != "$HERMES_MODEL" ]]; then
    log "Note: vLLM serves '$probed_id', not '$HERMES_MODEL' — using the served id."
    MODEL_ID="$probed_id"
  fi
fi

if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
  command -v tailscale >/dev/null 2>&1 || die "tailscale not found. Install it: curl -fsSL https://tailscale.com/install.sh | sh — then run: sudo tailscale up"
  tailscale status >/dev/null 2>&1 || die "Not signed in to Tailscale. Run: sudo tailscale up"
fi

# --- Image --------------------------------------------------------------------------

if docker image inspect "$HERMES_IMAGE" >/dev/null 2>&1; then
  log "Image $HERMES_IMAGE already present — skipping pull."
else
  log "Pulling $HERMES_IMAGE ..."
  docker pull "$HERMES_IMAGE" || die "docker pull $HERMES_IMAGE failed — check connectivity and the image name (HERMES_IMAGE)."
fi

# --- Instance ---------------------------------------------------------------------------

TS_URL=""
TS_HOST=""

container_exists() { docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$1"; }
container_running() { docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$1"; }

# setup_instance NAME DATA_DIR WEBAPP_PORT SERVE_PORT
#   SERVE_PORT: this instance's Tailscale Serve HTTPS listener port. 443
#   gives the portless URL; any other port gives https://<host>:<port>.
setup_instance() {
  local name="$1" data_dir="$2" port="$3" serve_port="$4"
  local webapp_host="127.0.0.1"
  if [[ "$REMOTE_ACCESS" == "direct" ]]; then
    webapp_host="0.0.0.0"
  fi

  log "Instance '$name': data dir $data_dir, webapp port $port"
  mkdir -p "$data_dir"

  local created=0 changed=0 auth_added=0 registered_now=0
  if container_exists "$name"; then
    if ! container_running "$name"; then
      log "Container $name exists but is stopped — starting it."
      docker start "$name"
    fi
  else
    # Refuse to collide with a leftover host-installed gateway: if something
    # already answers on this port, it owns it.
    local code
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$port/" 2>/dev/null || true)"
    if [[ "$code" == "200" || "$code" == "302" ]]; then
      die "Port $port is already in use — a host-installed Hermes gateway is probably still running. Stop it first (hermes gateway stop -y, then hermes gateway uninstall), then re-run."
    fi
    log "Creating container $name (image $HERMES_IMAGE, --restart unless-stopped, host network) ..."
    docker run -d \
      --name "$name" \
      --restart unless-stopped \
      --network host \
      -e "HERMES_UID=$(id -u)" \
      -e "HERMES_GID=$(id -g)" \
      -v "$data_dir:/opt/data" \
      "$HERMES_IMAGE" gateway run \
      || die "docker run failed for container $name (inspect with: docker logs $name)."
    created=1
  fi

  # Model slot + webapp listener + reasoning-effort tuning. Only changed
  # keys are written; an empty *_EFFORT override leaves its key unmanaged.
  local kv k v cur
  local -a knobs=(
    "model.provider=custom"
    "model.default=$MODEL_ID"
    "model.base_url=http://127.0.0.1:$VLLM_PORT/v1"
    "model.api_key=$API_KEY"
    "webapp.enabled=true"
    "webapp.host=$webapp_host"
    "webapp.port=$port"
  )
  [[ -n "$HERMES_REASONING_EFFORT" ]] \
    && knobs+=("agent.reasoning_effort=$HERMES_REASONING_EFFORT")
  [[ -n "$HERMES_AUX_COMPRESSION_EFFORT" ]] \
    && knobs+=("auxiliary.compression.reasoning_effort=$HERMES_AUX_COMPRESSION_EFFORT")
  [[ -n "$HERMES_AUX_VISION_EFFORT" ]] \
    && knobs+=("auxiliary.vision.reasoning_effort=$HERMES_AUX_VISION_EFFORT")
  for kv in ${knobs[@]+"${knobs[@]}"}; do
    k="${kv%%=*}"; v="${kv#*=}"
    cur="$(docker exec "$name" hermes config get "$k" 2>/dev/null || true)"
    if [[ "$cur" != "$v" ]]; then
      docker exec "$name" hermes config set "$k" "$v"
      changed=1
    fi
  done
  if (( changed )); then
    log "Config written for $name (model: $MODEL_ID @ 127.0.0.1:$VLLM_PORT, webapp: $webapp_host:$port)."
  else
    log "Config already up to date for $name."
  fi

  # Nous sign-in — the device-code URL is printed below; whoever completes
  # it in a browser becomes this instance's sign-in account.
  if docker exec "$name" hermes auth list 2>/dev/null | grep -qi nous; then
    log "Nous auth already configured for $name."
  else
    log "Signing in to Nous for $name — open the device-code URL in any browser ..."
    docker exec "$name" hermes auth add nous \
      || die "Nous sign-in did not complete for $name. Finish the sign-in in your browser, then re-run this script."
    auth_added=1
  fi

  # Exposure + sign-in registration.
  local reg_url=""
  if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
    local serve_status
    serve_status="$(tailscale serve status 2>/dev/null || true)"
    if printf '%s' "$serve_status" | grep -q "$serve_port"; then
      log "Tailscale Serve route for https port $serve_port already present."
    else
      log "Exposing $name on https port $serve_port -> 127.0.0.1:$port ..."
      tailscale serve --bg --https="$serve_port" "$port" || true
    fi
    # The tailnet URL is needed for the summary (and the first-run
    # registration) whether the route was just created or already existed.
    TS_URL="$(tailscale serve status 2>/dev/null | grep -oE 'https://[A-Za-z0-9.-]+\.ts\.net(:[0-9]+)?' | head -n1 || true)"
    if [[ -z "$TS_URL" ]]; then
      warn "Tailscale HTTPS certificates may not be enabled yet (the approval link, if any, was printed above)."
      warn "If Tailscale printed a one-click approval link, open it once, then re-run this script."
      die "Cannot proceed without the tailnet HTTPS URL."
    fi
    TS_HOST="${TS_URL#https://}"
    TS_HOST="${TS_HOST%%:*}"
    reg_url="https://${TS_HOST}$(url_suffix "$serve_port")"
  fi

  # Register the webapp sign-in callback (idempotent: the registration file
  # lives in the data dir and persists across container recreation).
  if docker exec "$name" test -f /opt/data/webapp/sign-in-registration.json >/dev/null 2>&1; then
    log "Webapp already registered for $name."
  elif [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
    log "Registering the webapp sign-in for $name at $reg_url ..."
    docker exec "$name" hermes webapp register --public-url "$reg_url" \
      || die "webapp register failed for $name — re-run this script after fixing the cause."
    registered_now=1
  else
    log "Registering the webapp sign-in for $name (LAN) ..."
    docker exec "$name" hermes webapp register --lan \
      || die "webapp register --lan failed for $name — re-run this script after fixing the cause."
    registered_now=1
  fi

  # Apply configuration with at most one restart per run.
  if (( created || changed || auth_added || registered_now )); then
    log "Restarting container $name to apply configuration ..."
    docker restart "$name"
  else
    log "Container $name already configured and running — no changes."
  fi
}

setup_instance "$HERMES_NAME" "$HERMES_DATA_DIR" "$WEBAPP_PORT" "$HERMES_SERVE_PORT"

# --- Summary ------------------------------------------------------------------------------

log "Done. Hermes Agent is running on the Spark."

if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
  INSTANCE_URL="https://${TS_HOST}$(url_suffix "$HERMES_SERVE_PORT")"
  cat <<EOF

  Instance
    Container:  $HERMES_NAME   (data: $HERMES_DATA_DIR)
    Webapp:     $INSTANCE_URL
    Sign in:   the Nous account that completed the device-code sign-in.

  Connect from a phone or laptop (device must be signed in to Tailscale):
    Browser:  open the webapp URL above.
    Mobile:   Hermes Mobile -> Connect to a Self-Hosted Server -> Direct ->
              the URL above. Note: the Mobile app is only documented with
              the portless 443 URL; on a non-443 port use the browser, or
              re-run with HERMES_SERVE_PORT=443 for the portless URL.
    Logs:     docker logs $HERMES_NAME

  To add a second person, run the script again with that person's own
  HERMES_NAME / HERMES_DATA_DIR / WEBAPP_PORT / HERMES_SERVE_PORT (all four
  must differ from this instance's).

EOF
else
  lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  [[ -n "$lan_ip" ]] || lan_ip="<spark-ip>"
  cat <<EOF

  Instance
    Container:  $HERMES_NAME   (data: $HERMES_DATA_DIR)
    Webapp:     http://$lan_ip:$WEBAPP_PORT

  Notes: plain-HTTP access inside the tailnet (encrypted by WireGuard) or
  on the LAN; the Nous OAuth sign-in gate is still engaged. If a firewall
  (ufw) is active and default-deny, allow the webapp port. The Hermes
  Mobile app is only documented over HTTPS tunnels — use --remote-access
  tailscale for phone support.
  Logs:  docker logs $HERMES_NAME

  To add a second person, run the script again with that person's own
  HERMES_NAME / HERMES_DATA_DIR / WEBAPP_PORT / HERMES_SERVE_PORT (all four
  must differ from this instance's).

EOF
fi