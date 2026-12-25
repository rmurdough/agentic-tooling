# agentic-tooling

Shell scripts for building local agentic-coding setups on Apple Silicon Macs.

The first toolchain: serve **Qwen4-35B-A3B (4-bit MLX)** locally through
**[oMLX](https://github.com/jundot/omlx)** and use it as a backend for
**[OpenCode](https://opencode.ai)** with a 256K context window — no cloud
API required.

## Requirements

- Apple Silicon Mac (M1–M5), macOS 15 (Sequoia) or newer
- [Homebrew](https://brew.sh)
- Full Xcode with the Metal toolchain (optional but strongly recommended —
  oMLX's native Qwen4 kernels are required for fast inference; without them
  Qwen4 falls back to much slower generic paths)
- `jq` (for OpenCode config merging), `curl`
- ~30 GB free disk for the model, plus ~32 GB+ unified memory recommended
  ( comfortable on 64 GB+ )

## Quick start

```bash
bin/setup-omlx.sh              # install oMLX (+ native Metal kernels if Xcode present)
bin/run-qwen4.sh --smoke       # download Qwen4, start server, wire up OpenCode, test

# use it:
opencode --model omlx/Qwen4-35B-A3B-4bit
```

## Scripts

### `bin/setup-omlx.sh`

Installs and configures [oMLX](https://github.com/jundot/omlx), an MLX
inference server with continuous batching and a tiered (RAM + SSD) KV cache.

- Preflight checks: macOS 15+, Apple Silicon, Homebrew
- Taps `jundot/omlx` and installs via Homebrew; automatically adds
  `--with-custom-kernel` when a full Xcode + Metal toolchain is detected
- Creates `~/.omlx/models` and `~/.omlx/cache`
- Verifies the install and reports native kernel status
- Idempotent: exits early if oMLX is already installed (`brew upgrade omlx`
  to update)

### `bin/run-qwen4.sh`

Downloads **`mlx-community/Qwen4-35B-A3B-4bit`** (MoE, ~35B total / 3.8B
active params, multimodal, 1M native context, Apache-2.0), serves it via
oMLX, and registers it in `~/.config/opencode/opencode.json` as the `omlx`
provider at a **256K context window** (262144 context / 229376 input /
32768 output, tools enabled).

| Flag | Effect |
|---|---|
| *(none)* | Download if needed, start oMLX as a background service, merge OpenCode config |
| `--expose` | Also bind `0.0.0.0` so VMs/LAN machines can connect (API-key auth enforced, see below) |
| `--foreground`, `-f` | Run `omlx serve` attached to the terminal with long-context optimizations: paged SSD KV cache (`~/.omlx/cache`) + 25% hot cache tier |
| `--smoke` | Send one test chat completion after the API is up (first request loads the model; may take a minute) |
| `--no-opencode` | Skip the `opencode.json` merge |
| `--no-download` | Skip the model download step |
| `--stop` | Stop the script-managed background server started with `--expose` |
| `--help` | Full usage |

| Env var | Default | Purpose |
|---|---|---|
| `MODEL_REPO` | `mlx-community/Qwen4-35B-A3B-4bit` | Hugging Face repo to download |
| `CONTEXT_TOKENS` | `262144` | Context window advertised to OpenCode (model supports 1M natively) |
| `PORT` | `8000` | oMLX API port |
| `HOT_CACHE_MAX_SIZE` | `25%` | In-memory KV hot-cache size (foreground/expose mode) |
| `PROVIDER_BASE_URL` | `http://localhost:8000/v1` | Base URL written into the OpenCode config (set to the Mac's LAN IP if OpenCode itself runs in a VM) |

Your OpenCode config is backed up with a timestamp before every merge;
merges are done with `jq` and are idempotent — re-running never duplicates
or clobbers existing providers.

## Using the model

- **OpenCode:** `opencode --model omlx/Qwen4-35B-A3B-4bit`, or pick
  "Qwen4 35B-A3B 4bit (local)" from the model picker.
- **Any OpenAI-compatible client:** base URL `http://localhost:8000/v1`,
  model id `Qwen4-35B-A3B-4bit`. oMLX also speaks the Anthropic Messages API
  at `/v1/messages`.
- **Admin dashboard:** `http://localhost:8000/admin` — monitor, benchmark,
  and tune per-model settings (e.g. Qwen4 `reasoning_effort`:
  `xhigh` / `high` / `low` / `off`).
- **Manage the service:** `omlx stop` / `omlx restart`; server log at
  `~/.omlx/logs/server.log`.

### VM / LAN access (`--expose`)

By default the server binds localhost only. `bin/run-qwen4.sh --expose`
binds `0.0.0.0` so VMs and other machines on the network can connect:

```bash
bin/run-qwen4.sh --expose          # background server on 0.0.0.0:8000
bin/run-qwen4.sh --stop            # stop the script-managed server
```

- oMLX **requires API-key auth for non-loopback binds**. The script
  generates a key once at `~/.omlx/api-key` (mode `0600`) and reuses it.
  Clients must send it as a Bearer token:

  ```bash
  curl -H "Authorization: Bearer $(cat ~/.omlx/api-key)" \
    http://<mac-ip>:8000/v1/models
  ```

- Connect to the IP of the network your VM is attached to: bridged networking
  uses this Mac's LAN IP; NAT/shared networking (UTM/Parallels/VMware) uses
  the host-side gateway or vmnet bridge address.
- If connections time out, check **System Settings → Network → Firewall**
  and allow incoming connections.
- Expose mode manages its own `omlx serve` process (pidfile at
  `~/.omlx/omlx-serve.pid`, log at `~/.omlx/logs/omlx-serve.log`) because
  the brew service runs zero-config localhost-only. If a localhost-only
  server is already running, stop it first (`omlx stop`).

### 256K context notes

- Qwen4's hybrid architecture (Gated DeltaNet + sparse attention) keeps KV
  cache growth far below a dense model, so 256K is comfortable on 64 GB+.
- For long OpenCode sessions, prefer `--foreground` (or enable the SSD cache
  in the admin dashboard for daemon mode): the paged SSD KV cache keeps
  conversation prefixes cached across requests *and* server restarts.
- Raise `CONTEXT_TOKENS` (e.g. `524288`) if you want more than 256K — the
  model handles 1M natively, but prefill time and memory grow with context.

## Repository layout

```
bin/            executable scripts (one concern per script)
AGENTS.md       conventions for AI agents and contributors
```

See `AGENTS.md` for script style, OpenCode config schema, and verification
expectations.