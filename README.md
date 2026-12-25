# agentic-tooling

Shell scripts for building local agentic-coding setups on Apple Silicon Macs.

The first toolchain: serve **Qwen4-35B-A3B (oQ4e MLX, with MTP head)** locally through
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
- ~35 GB free disk for the model, plus ~48 GB+ unified memory recommended
  (comfortable on 64 GB+)

## Quick start

```bash
bin/setup-omlx.sh              # install oMLX (+ native Metal kernels), enable API-key auth
bin/run-qwen4.sh --smoke       # download Qwen4, tune it, start server, wire up OpenCode, test

# use it:
opencode --model omlx/Qwen4-35B-A3B-oQ4e-mtp
```

## Scripts

### `bin/setup-omlx.sh`

Installs and configures [oMLX](https://github.com/jundot/omlx), an MLX
inference server with continuous batching and a tiered (RAM + SSD) KV cache.

- Preflight checks: macOS 15+, Apple Silicon, Homebrew
- Taps `jundot/omlx` and installs via Homebrew; automatically adds
  `--with-custom-kernel` when a full Xcode + Metal toolchain is detected
- Creates `~/.omlx/models` and `~/.omlx/cache`
- **Enables API-key auth for every client, localhost included.** One key is
  shared by `~/.omlx/api-key` (mode `0600`, read by `run-qwen4.sh` and
  OpenCode) and `~/.omlx/settings.json` (`auth.api_key`, with
  `skip_api_key_verification` and `allow_unauthenticated_inference` set to
  `false`). An existing key in `settings.json` is adopted so current
  clients keep working; otherwise a key is generated with
  `openssl rand -hex 32`. If the running server's auth settings changed,
  it is restarted (`omlx restart`). `settings.json` is backed up before
  any change.
- Verifies the install and reports native kernel status
- Idempotent: skips the install if oMLX is already present (`brew upgrade
  omlx` to update) and only rewrites auth settings when they differ

### `bin/run-qwen4.sh`

Downloads **`mlx-community/Qwen4-35B-A3B-oQ4e-mtp`** (MoE, ~35B total /
3.8B active params, multimodal, 1M native context, Apache-2.0; oMLX's
mixed-precision oQ4e quantization, ~35 GB, including the MTP head), tunes
it in `~/.omlx/model_settings.json`, serves it via oMLX, and registers it in
`~/.config/opencode/opencode.json` as the `omlx` provider at a **256K
context window** (262144 context / 229376 input / 32768 output, tools
enabled). The provider authenticates with
`"apiKey": "{file:$HOME/.omlx/api-key}"`, so the secret is never copied into
`opencode.json`.

Per-model oMLX settings it merges (backed up, idempotent; when they change
while the service is running, the service is restarted):

| Setting | Value | Why |
|---|---|---|
| `temperature` / `top_p` / `top_k` / `min_p` | `1.0` / `0.95` / `20` / `0.0` | Qwen4 recommended sampling (same as ai-tools' `medium` tier) |
| `presence_penalty` / `repetition_penalty` | `0.0` / `1.0` | Off, as in ai-tools; penalties distort code identifiers |
| `mtp_enabled` | `true` when the checkpoint ships `mtp.*` weights | Lightning MTP speculative decoding (faster decode). The plain `Qwen4-35B-A3B-4bit` checkpoint has no MTP weights |
| `thinking_budget_enabled` / `thinking_budget_tokens` | `true` / `12288` | Loop guard: oMLX forces `</think>` after the budget, so the model must answer or call a tool |
| `trust_remote_code` | `true` when the checkpoint ships tokenizer code | Required by the oQ4e-mtp checkpoint (its tokenizer is Python in the HF repo) |

| Flag | Effect |
|---|---|
| *(none)* | Download if needed, start oMLX as a background service, merge OpenCode config |
| `--expose` | Also bind `0.0.0.0` so VMs/LAN machines can connect (API-key auth enforced, see below) |
| `--foreground`, `-f` | Run `omlx serve` attached to the terminal with long-context optimizations: paged SSD KV cache (`~/.omlx/cache`) + 25% hot cache tier |
| `--smoke` | Send one test chat completion after the API is up (first request loads the model; may take a minute) |
| `--no-mtp` | Disable MTP speculative decoding for the model |
| `--no-opencode` | Skip the `opencode.json` merge |
| `--no-download` | Skip the model download step |
| `--stop` | Stop the script-managed background server started with `--expose` |
| `--help` | Full usage |

| Env var | Default | Purpose |
|---|---|---|
| `MODEL_REPO` | `mlx-community/Qwen4-35B-A3B-oQ4e-mtp` | Hugging Face repo to download; its basename is the oMLX model id |
| `CONTEXT_TOKENS` | `262144` | Context window advertised to OpenCode (model supports 1M natively) |
| `THINKING_BUDGET` | `12288` | Max reasoning tokens per response before oMLX forces the answer (`0` disables) |
| `PORT` | `8000` | oMLX API port |
| `HOT_CACHE_MAX_SIZE` | `25%` | In-memory KV hot-cache size (foreground/expose mode) |
| `PROVIDER_BASE_URL` | `http://localhost:8000/v1` | Base URL written into the OpenCode config (set to the Mac's LAN IP if OpenCode itself runs in a VM) |

Your OpenCode config is backed up with a timestamp before every merge;
merges are done with `jq` and are idempotent — re-running never duplicates
or clobbers existing providers.

## Using the model

- **OpenCode:** `opencode --model omlx/Qwen4-35B-A3B-oQ4e-mtp`, or pick
  "Qwen4 35B-A3B (Qwen4-35B-A3B-oQ4e-mtp, local)" from the model picker.
- **Any OpenAI-compatible client:** base URL `http://localhost:8000/v1`,
  model id `Qwen4-35B-A3B-oQ4e-mtp`, header
  `Authorization: Bearer $(cat ~/.omlx/api-key)` (required for localhost
  too). oMLX also speaks the Anthropic Messages API at `/v1/messages`
  (`x-api-key` header).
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

- API-key auth is already on for all clients after `bin/setup-omlx.sh`;
  oMLX also **refuses non-loopback binds without a key**, so if
  `~/.omlx/api-key` is missing the script generates one (mode `0600`) and
  reuses it. Clients must send it as a Bearer token:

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
  the brew service follows `~/.omlx/settings.json`. If another server is
  already running on the port with a different key, stop it first
  (`omlx stop`).

### Why the thinking budget (loop guard)

In one OpenCode session, Qwen4 at `reasoning_effort=high` (the template
default) spent 25 minutes deliberating without acting: three consecutive
responses produced 14K–26K tokens each, almost all reasoning, repeating
lines such as "Hmm, I'm going back and forth" dozens of times. Healthy
responses in the same session stayed under ~8.5K tokens. ai-tools' Qwen4
sampling is identical to ours (presence/repetition penalties off), so
copying it doesn't prevent this. The thinking budget does: at 12288 reasoning
tokens oMLX forces `</think>`, so the model has to answer or call a tool.
Lower it with `THINKING_BUDGET=8192` if loops persist; set it to `0` to
disable.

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