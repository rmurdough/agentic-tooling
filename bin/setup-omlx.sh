#!/usr/bin/env bash
#
# setup-omlx.sh — Install and configure oMLX (https://github.com/jundot/omlx),
# an MLX-based local LLM inference server for Apple Silicon.
#
# What it does:
#   1. Preflight checks (macOS 15+, Apple Silicon, Homebrew).
#   2. Taps jundot/omlx and installs oMLX via Homebrew, adding the native
#      custom Metal kernels when a full Xcode + Metal toolchain is present
#      (required for fast Qwen4 / Qwen3.5 / GLM inference; silently skipped
#      otherwise). Skipped if oMLX is already installed.
#   3. Creates the model and SSD-cache directories oMLX expects.
#   4. Enables API-key auth for ALL clients (localhost and remote): one key
#      shared by ~/.omlx/api-key (mode 0600, read by bin/run-qwen4.sh and
#      OpenCode) and ~/.omlx/settings.json (read by the oMLX server). An
#      existing key in either place is adopted; otherwise one is generated
#      with `openssl rand -hex 32`. If the server is running and its auth
#      settings changed, it is restarted with `omlx restart`.
#   5. Verifies the install and reports native kernel status.
#
# Idempotent: safe to re-run. Re-running on an installed system only
# re-checks auth. To update oMLX: brew update && brew upgrade omlx
#
# Usage:
#   bin/setup-omlx.sh          install oMLX + enable API-key auth
#   bin/setup-omlx.sh --help   show this help
#
# Environment overrides:
#   OMLX_HOME   oMLX state directory (default: ~/.omlx)
#
# Prerequisites: Homebrew (jq is installed via brew if missing).
#
# Next step: bin/run-qwen4.sh

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi
[[ $# -eq 0 ]] || { printf '\033[1;31merror:\033[0m Unknown argument: %s (see --help)\n' "$1" >&2; exit 1; }

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# True when two JSON files hold the same data (ignores formatting/key order),
# so a re-run never rewrites (or backs up) a file whose content is unchanged.
json_equal() { [[ "$(jq -cS . "$1")" == "$(jq -cS . "$2")" ]]; }

OMLX_HOME="${OMLX_HOME:-$HOME/.omlx}"
API_KEY_FILE="$OMLX_HOME/api-key"
SETTINGS_FILE="$OMLX_HOME/settings.json"

# --- Preflight ---------------------------------------------------------------

[[ "$(uname -s)" == "Darwin" ]] || die "oMLX runs on macOS only."
[[ "$(uname -m)" == "arm64" ]]  || die "oMLX requires Apple Silicon (arm64)."

os_major="$(sw_vers -productVersion | cut -d. -f1)"
(( os_major >= 15 )) || die "macOS 15.0 (Sequoia) or newer required; found $(sw_vers -productVersion)."

command -v brew >/dev/null 2>&1 || die "Homebrew not found. Install it from https://brew.sh and re-run."

# --- Install -----------------------------------------------------------------

if command -v omlx >/dev/null 2>&1; then
  log "oMLX is already installed: $(command -v omlx) — skipping install."
  omlx --version 2>/dev/null || true
else
  kernel_flag=()
  if xcrun --find metal >/dev/null 2>&1; then
    kernel_flag=(--with-custom-kernel)
    log "Full Xcode with Metal toolchain detected — installing with native custom kernels."
    log "(Required for fast Qwen4 inference. Kernel compilation can take several minutes.)"
  else
    warn "No Metal toolchain (Command Line Tools only?). Installing WITHOUT native custom kernels."
    warn "Qwen4/Qwen3.5 will fall back to much slower generic paths."
    warn "For fast inference install full Xcode, then: brew reinstall jundot/omlx/omlx --with-custom-kernel"
  fi

  log "Tapping jundot/omlx ..."
  brew tap jundot/omlx https://github.com/jundot/omlx

  log "Installing oMLX (this may take a while) ..."
  # Guarded expansion: bash 3.2 (macOS /bin/bash) treats "${empty[@]}" as unset
  # under `set -u`; the +_ idiom expands to nothing safely.
  # shellcheck disable=SC2086 # kernel_flag is intentionally word-split
  brew install jundot/omlx/omlx ${kernel_flag[@]+"${kernel_flag[@]}"}

  command -v omlx >/dev/null 2>&1 || die "brew install reported success but 'omlx' is not on PATH."
  log "Installed: $(command -v omlx)"
  omlx --version 2>/dev/null || true
fi

# --- Directories -------------------------------------------------------------

log "Ensuring oMLX directories under $OMLX_HOME ..."
mkdir -p "$OMLX_HOME/models" "$OMLX_HOME/cache"

# --- API-key auth (all clients, including localhost) --------------------------
# oMLX accepts unauthenticated requests only when no api_key is configured
# (or skip_api_key_verification is true). Setting a key with both opt-outs
# false makes every client — loopback included — send a Bearer token.

if ! command -v jq >/dev/null 2>&1; then
  log "Installing jq (needed to edit oMLX settings safely) ..."
  brew install jq
fi

file_key=""
[[ -s "$API_KEY_FILE" ]] && file_key="$(tr -d '[:space:]' < "$API_KEY_FILE")"
settings_key=""
if [[ -f "$SETTINGS_FILE" ]]; then
  settings_key="$(jq -r '.auth.api_key // empty' "$SETTINGS_FILE")" \
    || die "$SETTINGS_FILE is not valid JSON; fix or move it aside and re-run."
fi

if [[ -n "$settings_key" ]]; then
  # The running server already uses this key; adopting it keeps existing
  # clients working.
  api_key="$settings_key"
  if [[ -n "$file_key" && "$file_key" != "$settings_key" ]]; then
    backup="$API_KEY_FILE.bak.$(date +%Y%m%d-%H%M%S)"
    cp "$API_KEY_FILE" "$backup"
    warn "$API_KEY_FILE differed from the server's key; adopted the server's key (old file: $backup)."
  fi
  (( ${#api_key} >= 32 )) || warn "The existing oMLX API key is short (${#api_key} chars). To rotate: delete .auth.api_key from $SETTINGS_FILE and $API_KEY_FILE, then re-run."
elif [[ -n "$file_key" ]]; then
  api_key="$file_key"
else
  command -v openssl >/dev/null 2>&1 || die "openssl not found; cannot generate an API key."
  api_key="$(openssl rand -hex 32)"
  log "Generated a new oMLX API key."
fi

if [[ "$file_key" != "$api_key" ]]; then
  ( umask 077; printf '%s' "$api_key" > "$API_KEY_FILE" )
  log "Wrote API key -> $API_KEY_FILE (mode 0600)."
fi
chmod 600 "$API_KEY_FILE"

auth_changed=0
tmp="$(mktemp)"
if [[ -f "$SETTINGS_FILE" ]]; then
  jq --arg key "$api_key" '
      .auth //= {}
    | .auth.api_key = $key
    | .auth.skip_api_key_verification = false
    | .auth.allow_unauthenticated_inference = false' "$SETTINGS_FILE" > "$tmp"
  if json_equal "$tmp" "$SETTINGS_FILE"; then
    rm -f "$tmp"
    log "API-key auth already enabled in $SETTINGS_FILE."
  else
    backup="$SETTINGS_FILE.bak.$(date +%Y%m%d-%H%M%S)"
    cp "$SETTINGS_FILE" "$backup"
    chmod 600 "$backup"
    mv "$tmp" "$SETTINGS_FILE"
    auth_changed=1
    log "Enabled API-key auth in $SETTINGS_FILE (backup: $backup)."
  fi
else
  # oMLX fills every missing section with defaults, so a partial file is valid.
  jq -n --arg key "$api_key" '{
      version: "1.0",
      auth: { api_key: $key, skip_api_key_verification: false, allow_unauthenticated_inference: false }
    }' > "$tmp"
  mv "$tmp" "$SETTINGS_FILE"
  auth_changed=1
  log "Created $SETTINGS_FILE with API-key auth enabled."
fi
chmod 600 "$SETTINGS_FILE"

port="$(jq -r '.server.port // 8000' "$SETTINGS_FILE")"
if (( auth_changed )); then
  # A server already listening holds the old auth state in memory.
  if curl -s -o /dev/null --max-time 3 "http://localhost:$port/v1/models"; then
    log "Restarting the running oMLX server so the new auth settings take effect ..."
    omlx restart || warn "omlx restart failed. Restart the server manually so it picks up the API key."
  fi
fi

# --- Verify ------------------------------------------------------------------

py=""
for candidate in /opt/homebrew/opt/omlx/libexec/bin/python /usr/bin/env python3; do
  if "$candidate" -c "import omlx" >/dev/null 2>&1; then py="$candidate"; break; fi
done
if [[ -n "$py" ]]; then
  log "Native kernel status:"
  "$py" -c "from omlx.custom_kernels import native_kernel_status; print(native_kernel_status())" 2>/dev/null \
    || warn "Could not read native kernel status (non-fatal)."
else
  warn "Could not locate an omlx-capable Python to check kernel status (non-fatal)."
fi

log "Done. oMLX is ready (API-key auth required for all clients)."
cat <<EOF

Next steps:
  1. Download and serve the Qwen4 model:   bin/run-qwen4.sh
  2. Or start the server manually:         omlx serve --model-dir "$OMLX_HOME/models"
  3. Admin dashboard:                      http://localhost:$port/admin
  4. Clients authenticate with:            Authorization: Bearer \$(cat $API_KEY_FILE)
EOF
