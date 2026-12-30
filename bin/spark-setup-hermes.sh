#!/usr/bin/env bash
#
# spark-setup-hermes.sh — Install and configure Nous Research's Hermes Agent
# as an always-on server on an NVIDIA DGX Spark, serving the local Qwen4
# vLLM model, reachable from phone/laptop clients via Tailscale Serve +
# Nous Portal OAuth.
#
# What it does:
#   1. Preflight: Linux/DGX OS check, required CLIs (curl, git, systemctl),
#      the vLLM API key from bin/spark-setup-qwen4.sh, and a probe of the
#      local vLLM (a warning, not fatal, when the server is not running yet).
#   2. Installs Hermes Agent with the official non-interactive installer
#      (skipped when 'hermes' is already present); the gateway service is
#      NOT started by the installer — it is installed after config below, so
#      it never starts unconfigured.
#   3. Points Hermes' model slot at the local vLLM (provider 'custom',
#      model id cross-checked against the live /v1/models, API key read from
#      $SPARK_HOME/api-key). ~/.hermes/config.yaml is backed up (timestamped)
#      before the first write and only changed keys are set.
#   4. Signs in to Nous via the device-code flow (skipped when already
#      authenticated).
#   5. (tailscale mode) Exposes the webapp with Tailscale Serve and captures
#      the tailnet HTTPS URL; when HTTPS certificates are not enabled yet it
#      prints Tailscale's approval guidance and stops with re-run
#      instructions instead of registering a broken public URL.
#   6. Registers the webapp (--public-url in tailscale mode, --lan in
#      direct mode) and builds the Webapp renderer the gateway serves.
#   7. Installs the gateway systemd-user service and starts it (restarting
#      only when config changed while it was already running).
#   8. Verifies the hermes-mobile-app-connector plugin (install + enable it
#      when missing) for phone push.
#   9. Prints a summary with the exact phone/laptop connection steps.
#
# Idempotent: safe to re-run. An already-configured box is a strict no-op
# (no installer re-run, no config writes, no new backups, no service churn).
# State lives in Hermes' own ~/.hermes (not $SPARK_HOME) — upstream tooling
# (hermes update, plugins, docs) assumes that location.
#
# Usage:
#   bin/spark-setup-hermes.sh                            set up (tailscale mode)
#   bin/spark-setup-hermes.sh --remote-access direct     LAN/VPN instead of Tailscale
#   bin/spark-setup-hermes.sh --stop                     stop the gateway service
#   bin/spark-setup-hermes.sh --help                     show this help
#
# Environment overrides:
#   SPARK_HOME              state directory of the Qwen4 track (default:
#                           ~/.spark-qwen4)
#   VLLM_PORT               Qwen4 vLLM API port (default: 8000 — must match
#                           bin/spark-run-qwen4.sh's PORT)
#   HERMES_MODEL            model id to configure when /v1/models cannot be
#                           probed (default: Qwen4-35B-A3B)
#   API_KEY_FILE            vLLM API key file (default: $SPARK_HOME/api-key)
#   WEBAPP_PORT             Hermes webapp port on loopback (default: 9120)
#   REMOTE_ACCESS          tailscale | direct (default: tailscale; same value
#                           as --remote-access)
#   HERMES_INSTALLER_URL   official installer (default:
#                           https://hermesagent.com/install.sh)
#
# Prerequisite: run bin/spark-setup-qwen4.sh first (API key), and have
# Tailscale installed + signed in on the Spark for the default mode
# (curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up),
# plus a free Nous account (no subscription needed for self-hosted).

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,62p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Configuration -----------------------------------------------------------

SPARK_HOME="${SPARK_HOME:-$HOME/.spark-qwen4}"
VLLM_PORT="${VLLM_PORT:-8000}"
HERMES_MODEL="${HERMES_MODEL:-Qwen4-35B-A3B}"
API_KEY_FILE="${API_KEY_FILE:-$SPARK_HOME/api-key}"
WEBAPP_PORT="${WEBAPP_PORT:-9120}"
REMOTE_ACCESS="${REMOTE_ACCESS:-tailscale}"
HERMES_INSTALLER_URL="${HERMES_INSTALLER_URL:-https://hermesagent.com/install.sh}"

HERMES_CONFIG="$HOME/.hermes/config.yaml"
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

# --- Preflight ------------------------------------------------------------------

[[ "$(uname -s)" == "Linux" ]] || die "spark-setup-hermes.sh installs and configures Hermes Agent on the Spark itself and must run on the Spark (Linux / DGX OS), not on macOS."
[[ "$(uname -m)" == "aarch64" ]] || warn "Not running on aarch64 — this toolchain is tested on DGX Spark (GB10). Continuing, but behavior on other hardware is not guaranteed."

# Resolve hermes: the installer publishes to ~/.local/bin and updates shell rc
# files, so the current shell will not have it on PATH yet.
HERMES_BIN="$(command -v hermes 2>/dev/null || true)"
if [[ -z "$HERMES_BIN" || ! -x "$HERMES_BIN" ]]; then
  HERMES_BIN="$HOME/.local/bin/hermes"
fi

if (( DO_STOP )); then
  [[ -x "$HERMES_BIN" ]] || die "hermes not found. Run bin/spark-setup-hermes.sh (without --stop) first."
  log "Stopping the Hermes gateway service (state and config are kept) ..."
  "$HERMES_BIN" gateway stop -y
  log "Done. Start it again with: bin/spark-setup-hermes.sh"
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl not found."
command -v git >/dev/null 2>&1 || die "git not found. DGX OS ships git; install it first."
command -v systemctl >/dev/null 2>&1 || die "systemctl not found — the Hermes gateway runs as a systemd user service. DGX OS ships systemd; on other hosts enable it first."

[[ "$VLLM_PORT" =~ ^[0-9]+$ ]] || die "VLLM_PORT must be a number (got '$VLLM_PORT')."
[[ "$WEBAPP_PORT" =~ ^[0-9]+$ ]] || die "WEBAPP_PORT must be a number (got '$WEBAPP_PORT')."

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

if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
  command -v tailscale >/dev/null 2>&1 || die "tailscale not found. Install it: curl -fsSL https://tailscale.com/install.sh | sh — then run: sudo tailscale up"
  tailscale status >/dev/null 2>&1 || die "Not signed in to Tailscale. Run: sudo tailscale up"
fi

# --- Step 1: install Hermes (if missing) ------------------------------------------

if [[ -x "$HERMES_BIN" ]]; then
  log "Hermes Agent already installed ($HERMES_BIN) — skipping the installer."
else
  log "Installing Hermes Agent (official installer, non-interactive) ..."
  if ! curl -fsSL "$HERMES_INSTALLER_URL" | bash -s -- --non-interactive --skip-setup --no-gateway-service; then
    die "Hermes installer failed (see $HERMES_INSTALLER_URL)."
  fi
  export PATH="$HOME/.local/bin:$PATH"
  hash -r 2>/dev/null || true
  HERMES_BIN="$(command -v hermes 2>/dev/null || true)"
  [[ -x "$HERMES_BIN" ]] || HERMES_BIN="$HOME/.local/bin/hermes"
  [[ -x "$HERMES_BIN" ]] || die "The installer finished but 'hermes' is still not executable (looked on PATH and at $HOME/.local/bin/hermes)."
fi

# --- Step 2: model slot -----------------------------------------------------------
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

cur_provider="$("$HERMES_BIN" config get model.provider 2>/dev/null || true)"
cur_default="$("$HERMES_BIN" config get model.default 2>/dev/null || true)"
cur_base_url="$("$HERMES_BIN" config get model.base_url 2>/dev/null || true)"
cur_api_key="$("$HERMES_BIN" config get model.api_key 2>/dev/null || true)"
want_provider="custom"
want_default="$MODEL_ID"
want_base_url="http://127.0.0.1:$VLLM_PORT/v1"
want_api_key="$API_KEY"

CONFIG_CHANGED=0
if [[ "$cur_provider" == "$want_provider" && "$cur_default" == "$want_default" \
   && "$cur_base_url" == "$want_base_url" && "$cur_api_key" == "$want_api_key" ]]; then
  log "Model config already up to date."
else
  if [[ -f "$HERMES_CONFIG" ]]; then
    stamp="$(date +%Y%m%d-%H%M%S)"
    cp "$HERMES_CONFIG" "$HERMES_CONFIG.bak.$stamp"
    log "Backed up Hermes config to $HERMES_CONFIG.bak.$stamp"
  fi
  if [[ "$cur_provider" != "$want_provider" ]]; then
    "$HERMES_BIN" config set model.provider "$want_provider"; CONFIG_CHANGED=1
  fi
  if [[ "$cur_default" != "$want_default" ]]; then
    "$HERMES_BIN" config set model.default "$want_default"; CONFIG_CHANGED=1
  fi
  if [[ "$cur_base_url" != "$want_base_url" ]]; then
    "$HERMES_BIN" config set model.base_url "$want_base_url"; CONFIG_CHANGED=1
  fi
  if [[ "$cur_api_key" != "$want_api_key" ]]; then
    "$HERMES_BIN" config set model.api_key "$want_api_key"; CONFIG_CHANGED=1
  fi
  log "Model slot configured: $want_provider / $want_default @ $want_base_url"
fi

# --- Step 3: Nous auth ---------------------------------------------------------------

if "$HERMES_BIN" auth list 2>/dev/null | grep -qi nous; then
  log "Nous auth already configured."
else
  log "Signing in to Nous — complete the device-code sign-in in any browser ..."
  if ! "$HERMES_BIN" auth add nous; then
    die "Nous sign-in did not complete. Finish the sign-in in your browser, then re-run this script."
  fi
fi

# --- Step 4: remote exposure -----------------------------------------------------------

TS_URL=""
if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
  # Warn (once) about unrelated existing Serve routes; never touch them.
  serve_routes="$(tailscale serve status 2>/dev/null || true)"
  if [[ -n "$serve_routes" ]] && ! printf '%s' "$serve_routes" | grep -q "$WEBAPP_PORT"; then
    warn "Unrelated Tailscale Serve routes exist and were left untouched."
  fi
  log "Exposing the webapp on port $WEBAPP_PORT with Tailscale Serve ..."
  tailscale serve --bg "$WEBAPP_PORT" || true
  TS_URL="$(tailscale serve status 2>/dev/null | grep -oE 'https://[A-Za-z0-9.-]+\.ts\.net' | head -n1 || true)"
  if [[ -z "$TS_URL" ]]; then
    warn "Tailscale HTTPS certificates may not be enabled yet (the approval link, if any, was printed above)."
    warn "If Tailscale printed a one-click approval link, open it once, then re-run this script."
    die "Cannot proceed without the tailnet HTTPS URL."
  fi
  "$HERMES_BIN" webapp register --public-url "$TS_URL"
else
  "$HERMES_BIN" webapp register --lan
fi

# --- Webapp renderer -----------------------------------------------------------------
# The gateway serves the browser workspace from a separately built renderer
# bundle; without it the gateway reports "The Webapp is not built". hermes
# builds it on demand and checks freshness, so calling it unconditionally is
# safe and idempotent.
log "Building the Webapp renderer for the gateway ..."
"$HERMES_BIN" webapp --build-only || die "Webapp renderer build failed — run 'hermes webapp' on the Spark for its guidance, then re-run this script."

# --- Step 5: gateway service --------------------------------------------------------------

"$HERMES_BIN" gateway install --if-missing
gw_status="$("$HERMES_BIN" gateway status 2>&1 || true)"
GATEWAY_RUNNING=0
RESTARTED=0
if [[ "$gw_status" == *running* ]]; then
  GATEWAY_RUNNING=1
  if (( CONFIG_CHANGED )); then
    log "Gateway is running and the config changed — restarting to apply it."
    "$HERMES_BIN" gateway restart --detach
    RESTARTED=1
  else
    log "Gateway already running; no config changes."
  fi
else
  log "Starting the Hermes gateway service ..."
  "$HERMES_BIN" gateway start
  GATEWAY_RUNNING=1
fi

# --- Step 6: mobile connector plugin ----------------------------------------------------------

PLUGIN_CHANGED=0
if "$HERMES_BIN" plugins list 2>/dev/null | grep -qi "hermes-mobile-app-connector"; then
  log "hermes-mobile-app-connector already present."
else
  log "Installing the hermes-mobile-app-connector plugin (phone push) ..."
  "$HERMES_BIN" plugins install hermes-mobile-app-connector
  "$HERMES_BIN" plugins enable hermes-mobile-app-connector
  PLUGIN_CHANGED=1
fi

# Apply changes with at most one restart per run.
if (( (CONFIG_CHANGED || PLUGIN_CHANGED) && GATEWAY_RUNNING && ! RESTARTED )); then
  log "Restarting the gateway to apply changes ..."
  "$HERMES_BIN" gateway restart --detach
fi

# --- Step 7: summary ------------------------------------------------------------------------------

log "Done. Hermes Agent gateway is running on the Spark."

if [[ "$REMOTE_ACCESS" == "tailscale" ]]; then
  cat <<EOF

  Model:   $MODEL_ID (vLLM at http://127.0.0.1:$VLLM_PORT/v1)
  Webapp:  $("$HERMES_BIN" webapp --status 2>/dev/null || true)

Connect from your phone or laptop:
  1. Make sure this device is signed in to Tailscale.
  2. Hermes Mobile -> Connect to a Self-Hosted Server -> Direct -> $TS_URL
     (no port).
  3. Sign in with your Nous account.
  4. Pair push notifications under Settings -> Notifications.
  Laptop: 'hermes' CLI/TUI over SSH, Hermes Desktop, or a browser at $TS_URL.

  Logs: ~/.hermes/logs (gateway.log, agent.log)

EOF
else
  lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  [[ -n "$lan_ip" ]] || lan_ip="<spark-ip>"
  cat <<EOF

  Model:   $MODEL_ID (vLLM at http://127.0.0.1:$VLLM_PORT/v1)
  Webapp:  $("$HERMES_BIN" webapp --status 2>/dev/null || true)

  Webapp (LAN): http://$lan_ip:$WEBAPP_PORT
  Note: plain-HTTP LAN/VPN access still requires the Nous OAuth sign-in, and
  the Hermes Mobile app is only documented over HTTPS tunnels (Tailscale
  Serve) — use --remote-access tailscale for phone support.

  Logs: ~/.hermes/logs (gateway.log, agent.log)

EOF
fi