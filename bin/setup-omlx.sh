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
#      otherwise).
#   3. Creates the model and SSD-cache directories oMLX expects.
#   4. Verifies the install and reports native kernel status.
#
# Idempotent: safe to re-run. If oMLX is already installed the script exits
# early — use `brew upgrade omlx` to update.
#
# Usage:
#   bin/setup-omlx.sh          install oMLX (interactive brew prompts possible)
#   bin/setup-omlx.sh --help   show this help
#
# Next step: bin/run-qwen4.sh

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

OMLX_HOME="${OMLX_HOME:-$HOME/.omlx}"

# --- Preflight ---------------------------------------------------------------

[[ "$(uname -s)" == "Darwin" ]] || die "oMLX runs on macOS only."
[[ "$(uname -m)" == "arm64" ]]  || die "oMLX requires Apple Silicon (arm64)."

os_major="$(sw_vers -productVersion | cut -d. -f1)"
(( os_major >= 15 )) || die "macOS 15.0 (Sequoia) or newer required; found $(sw_vers -productVersion)."

command -v brew >/dev/null 2>&1 || die "Homebrew not found. Install it from https://brew.sh and re-run."

if command -v omlx >/dev/null 2>&1; then
  log "oMLX is already installed: $(command -v omlx)"
  omlx --version 2>/dev/null || true
  log "Nothing to do. To update: brew update && brew upgrade omlx"
  exit 0
fi

# --- Install -----------------------------------------------------------------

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

# --- Directories -------------------------------------------------------------

log "Creating oMLX directories under $OMLX_HOME ..."
mkdir -p "$OMLX_HOME/models" "$OMLX_HOME/cache"

# --- Verify ------------------------------------------------------------------

command -v omlx >/dev/null 2>&1 || die "brew install reported success but 'omlx' is not on PATH."
log "Installed: $(command -v omlx)"
omlx --version 2>/dev/null || true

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

log "Done. oMLX is ready."
cat <<EOF

Next steps:
  1. Download and serve the Qwen4 model:   bin/run-qwen4.sh
  2. Or start the server manually:         omlx serve --model-dir "$OMLX_HOME/models"
  3. Admin dashboard:                      http://localhost:8000/admin
EOF