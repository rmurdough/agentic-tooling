#!/usr/bin/env bash
#
# spark-setup-hermes.sh — Run Nous Research's Hermes Agent as an always-on
# server on an NVIDIA DGX Spark, serving the local Qwen4 vLLM model and
# reachable from phone/laptop clients via Tailscale Serve + Nous Portal
# OAuth. Two containers run side by side from the official image
# (nousresearch/hermes-agent): the owner's agent and a second person's
# agent, each with its own data directory, webapp port, Nous sign-in, and
# (in tailscale mode) its own Tailscale Serve route. --restart
# unless-stopped brings both back at boot; the container is the isolation
# boundary between the two people.
#
# What it does:
#   1. Preflight: Linux/DGX OS check, docker + a responsive daemon, curl,
#      the vLLM API key from bin/spark-setup-qwen4.sh, and a probe of the
#      local vLLM (a warning, not fatal, when the server is not running
#      yet).
#   2. Pulls HERMES_IMAGE when it is not present locally.
#   3. Per instance (owner, then the second person unless --no-second):
#      creates the data dir; refuses to start when the webapp port is
#      already taken (a leftover host-installed gateway would collide);
#      runs the container (host networking, restart-unless-stopped,
#      HERMES_UID/GID matched to the data-dir owner); points the model
#      slot at the local vLLM (model id cross-checked against the live
#      /v1/models, API key from $SPARK_HOME/api-key) and the webapp at
#      the right bind/port; signs in to Nous via the device-code flow
#      (the second instance signs in with the second person's account);
#      exposes the webapp — tailscale mode: a dedicated Tailscale Serve
#      HTTPS port per instance (9440 owner, 9441 second by default;
#      HERMES_SERVE_PORT=443 restores the portless URL the Mobile app
#      documents) then 'hermes webapp register --public-url'; direct mode:
#      'hermes webapp register --lan'; and restarts the container when
#      anything changed. The webapp renderer is baked into the image, so
#      there is nothing to build.
#   4. Prints a summary with the exact phone/laptop connection steps.
#
# Idempotent: safe to re-run. An already-configured box is a strict no-op
# (no pull, no container churn, no config writes, no sign-in re-runs, no
# restarts). Data lives in the per-person mounted dirs
# (~/.hermes-rmurdough / ~/.hermes-pmurdough) — the image is stateless and
# can be upgraded by pulling + recreating.
#
# Usage:
#   bin/spark-setup-hermes.sh                            set up both instances (tailscale mode)
#   bin/spark-setup-hermes.sh --remote-access direct     tailnet/LAN plain HTTP instead
#   bin/spark-setup-hermes.sh --no-second                set up only the owner's instance
#   bin/spark-setup-hermes.sh --stop                     stop both containers (data kept)
#   bin/spark-setup-hermes.sh --help                     show this help
#
# Environment overrides:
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
#   HERMES_NAME                owner container name (default: hermes)
#   HERMES_DATA_DIR             owner data dir, mounted at /opt/data
#                              (default: ~/.hermes-rmurdough)
#   WEBAPP_PORT                owner webapp port (default: 9120)
#   HERMES_SERVE_PORT          owner Tailscale Serve HTTPS port (default:
#                              9440; 443 gives the portless URL)
#   HERMES_SECOND_NAME          second container name (default:
#                              hermes-pmurdough)
#   HERMES_SECOND_DATA_DIR      second data dir (default:
#                              ~/.hermes-pmurdough)
#   HERMES_SECOND_PORT         second webapp port (default: 9121)
#   HERMES_SECOND_SERVE_PORT    second Tailscale Serve HTTPS port (default:
#                              9441)
#   REMOTE_ACCESS               tailscale | direct (default: tailscale;
#                              same value as --remote-access)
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
# enabled linger), then re-run. The data dirs start fresh; the host-era
# ~/.hermes is no longer used and can be removed once you're sure. If an
# old host-era Tailscale Serve route exists (443 -> 9120), remove it:
# 'tailscale serve status' to inspect, then 'tailscale serve --https=443
# off'.
#
# Upgrade note: HERMES_IMAGE is a mutable tag. To upgrade: docker pull
# $HERMES_IMAGE, docker rm -f the containers, then re-run this script
# (the data dirs are kept and re-used).

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,96p' "$0" | sed 's/^# \{0,1\}//'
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
HERMES_NAME="${HERMES_NAME:-hermes}"
HERMES_DATA_DIR="${HERMES_DATA_DIR:-$HOME/.hermes-rmurdough}"
WEBAPP_PORT="${WEBAPP_PORT:-9120}"
HERMES_SERVE_PORT="${HERMES_SERVE_PORT:-9440}"
HERMES_SECOND_NAME="${HERMES_SECOND_NAME:-hermes-pmurdough}"
HERMES_SECOND_DATA_DIR="${HERMES_SECOND_DATA_DIR:-$HOME/.hermes-pmurdough}"
HERMES_SECOND_PORT="${HERMES_SECOND_PORT:-9121}"
HERMES_SECOND_SERVE_PORT="${HERMES_SECOND_SERVE_PORT:-9441}"
REMOTE_ACCESS="${REMOTE_ACCESS:-tailscale}"
DO_STOP=0
NO_SECOND=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stop) DO_STOP=1; shift ;;
    --no-second) NO_SECOND=1; shift ;;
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

for var in VLLM_PORT WEBAPP_PORT HERMES_SERVE_PORT HERMES_SECOND_PORT HERMES_SECOND_SERVE_PORT; do
  [[ "${!var}" =~ ^[0-9]+$ ]] || die "$var must be a number (got '${!var}')."
done
# Host networking + Tailscale Serve share one port space: the two webapp
# listeners and the two serve HTTPS listeners must all be distinct.
distinct_ports="$(printf '%s\n' "$WEBAPP_PORT" "$HERMES_SERVE_PORT" "$HERMES_SECOND_PORT" "$HERMES_SECOND_SERVE_PORT" | sort -u | wc -l | tr -d '[:space:]')"
[[ "$distinct_ports" == "4" ]] \
  || die "WEBAPP_PORT ($WEBAPP_PORT), HERMES_SERVE_PORT ($HERMES_SERVE_PORT), HERMES_SECOND_PORT ($HERMES_SECOND_PORT) and HERMES_SECOND_SERVE_PORT ($HERMES_SECOND_SERVE_PORT) must all differ — host networking and Tailscale Serve share one port space."

# --- Preflight ------------------------------------------------------------------

[[ "$(uname -s)" == "Linux" ]] || die "spark-setup-hermes.sh runs the Hermes Agent containers on the Spark itself and must run on the Spark (Linux / DGX OS), not on macOS."
[[ "$(uname -m)" == "aarch64" ]] || warn "Not running on aarch64 — this toolchain is tested on DGX Spark (GB10). Continuing, but behavior on other hardware is not guaranteed."

command -v docker >/dev/null 2>&1 \
  || die "docker not found. DGX OS ships Docker; on other hosts install it first (https://docs.docker.com/engine/install/)."
docker info >/dev/null 2>&1 \
  || die "Docker daemon not responding ('docker info' failed) — start it (e.g. sudo systemctl start docker) and re-run."

if (( DO_STOP )); then
  all_names="$(docker ps -a --format '{{.Names}}' 2>/dev/null || true)"
  to_stop=()
  for n in "$HERMES_NAME" "$HERMES_SECOND_NAME"; do
    if printf '%s\n' "$all_names" | grep -qx "$n"; then
      to_stop+=("$n")
    fi
  done
  if (( ${#to_stop[@]} == 0 )); then
    log "No Hermes containers found — nothing to stop."
    exit 0
  fi
  log "Stopping Hermes containers (${#to_stop[@]} found; data directories are kept) ..."
  docker stop ${to_stop[@]+"${to_stop[@]}"}
  log "Done. Start them again with: bin/spark-setup-hermes.sh"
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

# --- Instances ---------------------------------------------------------------------------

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

  # Model slot + webapp listener. Only changed keys are written.
  local kv k v cur
  for kv in \
    "model.provider=custom" \
    "model.default=$MODEL_ID" \
    "model.base_url=http://127.0.0.1:$VLLM_PORT/v1" \
    "model.api_key=$API_KEY" \
    "webapp.enabled=true" \
    "webapp.host=$webapp_host" \
    "webapp.port=$port"; do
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
if (( ! NO_SECOND )); then
  setup_instance "$HERMES_SECOND_NAME" "$HERMES_SECOND_DATA_DIR" "$HERMES_SECOND_PORT" "$HERMES_SECOND_SERVE_PORT"
fi

# --- Summary ------------------------------------------------------------------------------

log "Done. Hermes Agent is running on the Spark."

if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
  OWNER_URL="https://${TS_HOST}$(url_suffix "$HERMES_SERVE_PORT")"
  SECOND_URL="https://${TS_HOST}$(url_suffix "$HERMES_SECOND_SERVE_PORT")"
  cat <<EOF

  Owner instance
    Container:  $HERMES_NAME   (data: $HERMES_DATA_DIR)
    Webapp:     $OWNER_URL
    Sign in:   the Nous account that ran this script.

EOF
  if (( NO_SECOND )); then
    cat <<EOF
  Second instance: skipped (--no-second).

EOF
  else
    cat <<EOF
  Second instance
    Container:  $HERMES_SECOND_NAME   (data: $HERMES_SECOND_DATA_DIR, webapp port $HERMES_SECOND_PORT)
    Webapp:     $SECOND_URL
    Sign in:   the second person's own Nous account — they complete the
               device-code sign-in, so only they can sign in to this
               instance.

EOF
  fi
  cat <<EOF
  Connect from a phone or laptop (device must be signed in to Tailscale):
    Browser:  open the webapp URL above.
    Mobile:   Hermes Mobile -> Connect to a Self-Hosted Server -> Direct ->
              the owner URL. Note: the Mobile app is only documented with
              the portless 443 URL; on a non-443 port (the default here)
              use the browser, or re-run with HERMES_SERVE_PORT=443 for the
              portless URL.
    Logs:     docker logs $HERMES_NAME
EOF
  if (( ! NO_SECOND )); then
    printf '            docker logs %s\n\n' "$HERMES_SECOND_NAME"
  else
    printf '\n'
  fi
else
  lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  [[ -n "$lan_ip" ]] || lan_ip="<spark-ip>"
  cat <<EOF

  Owner instance
    Container:  $HERMES_NAME   (data: $HERMES_DATA_DIR)
    Webapp:     http://$lan_ip:$WEBAPP_PORT

EOF
  if (( ! NO_SECOND )); then
    cat <<EOF
  Second instance
    Container:  $HERMES_SECOND_NAME   (data: $HERMES_SECOND_DATA_DIR)
    Webapp:     http://$lan_ip:$HERMES_SECOND_PORT
    Sign in:    the second person's own Nous account.

EOF
  fi
  cat <<EOF
  Notes: plain-HTTP access inside the tailnet (encrypted by WireGuard) or
  on the LAN; the Nous OAuth sign-in gate is still engaged. If a firewall
  (ufw) is active and default-deny, allow the webapp ports. The Hermes
  Mobile app is only documented over HTTPS tunnels — use --remote-access
  tailscale for phone support.
  Logs:  docker logs $HERMES_NAME
EOF
  if (( ! NO_SECOND )); then
    printf '         docker logs %s\n\n' "$HERMES_SECOND_NAME"
  else
    printf '\n'
  fi
fi