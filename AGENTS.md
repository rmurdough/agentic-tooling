# AGENTS.md

Guidance for AI agents (and humans) working in this repository.

## Project purpose

`agentic-tooling` is a small collection of shell scripts for building local
agentic-coding setups on Apple Silicon Macs. The first toolchain targets
**oMLX** (MLX inference server) serving **Qwen4-35B-A3B 4-bit** into
**OpenCode**.

## Repository layout

```
bin/            executable shell scripts, one concern per script
README.md       user-facing documentation
AGENTS.md       this file
```

New scripts go in `bin/`, are named `<verb>-<noun>.sh` (kebab-case), and are
committed with the executable bit set (`chmod +x`). Update `README.md` in the
same change when adding or altering a script's behavior or flags.

## Platform constraints

- **macOS only, Apple Silicon required.** Scripts preflight-check
  `uname -s == Darwin` and `uname -m == arm64`; keep those checks.
- Homebrew is the only supported package manager for installs.
- No Python/Node code lives in this repo; scripts may *require* external
  CLIs (`brew`, `curl`, `jq`, `hf`/`uvx`, `omlx`) but must check for them and
  fail with an actionable message.

## Shell script conventions

Follow the style already established in `bin/setup-omlx.sh` and
`bin/run-qwen4.sh`:

- `#!/usr/bin/env bash` + `set -euo pipefail` at the top.
- Header comment block: purpose, what it does (numbered steps), usage,
  environment overrides, prerequisites. `--help` is rendered from this header
  with `sed -n '<range>p' "$0" | sed 's/^# \{0,1\}//'` — if you edit the
  header, fix the line range.
- Logging helpers: `log` (blue `==>` prefix), `warn` (yellow, to stderr),
  `die` (red, to stderr, exits 1). ANSI colors are unconditional.
- **Idempotency is mandatory.** Every script must be safe to re-run: skip
  completed work (installed tools, downloaded models, merged config) and
  detect already-running services.
- Configuration via environment variables with defaults
  (`MODEL_REPO="${MODEL_REPO:-...}"`), plus CLI flags parsed in a `case`
  loop that dies on unknown arguments.
- **bash 3.2 compatibility:** macOS `/bin/bash` is 3.2, where
  `"${possibly_empty_array[@]}"` fails under `set -u`. Use the guarded
  expansion `${arr[@]+"${arr[@]}"}` for any array that may be empty.
- Document every env override and flag in the header block.
- Never mutate user config in place without a timestamped backup
  (`cp file "$file.bak.$(date +%Y%m%d-%H%M%S)"`).

## OpenCode integration conventions

- User config lives at `~/.config/opencode/opencode.json` (v2 schema).
- Custom providers use the `providers` map with the openai-compatible
  package:

  ```json
  "omlx": {
    "package": "@opencode/ai/providers/openai-compatible",
    "name": "oMLX (local)",
    "settings": { "baseURL": "http://localhost:8000/v1" },
    "models": {
      "<model-id>": {
        "name": "<display name>",
        "limit": { "context": N, "input": N, "output": N },
        "capabilities": { "input": ["text"], "output": ["text"], "tools": true }
      }
    }
  }
  ```

- Merge config with `jq` (`.providers //= {} | .providers.omlx = $block`),
  never with text templating or `sed`. Merges must preserve all existing
  keys and be idempotent.
- Config convention: `input = context - output`; model ids exposed to
  OpenCode are `<provider-key>/<model-id>`.

## oMLX / model facts (keep current)

- oMLX: https://github.com/jundot/omlx — `brew tap jundot/omlx
  https://github.com/jundot/omlx && brew install jundot/omlx/omlx
  [--with-custom-kernel]`. Native Metal kernels need full Xcode + Metal
  toolchain and are **required for fast Qwen4** (QSA / gated residual).
- Default API: `http://localhost:8000/v1` (OpenAI- and
  Anthropic-compatible); admin dashboard at `/admin`; settings persisted to
  `~/.omlx/settings.json`.
- Model dir convention: `~/.omlx/models/<Model-Dir-Name>/`; the directory
  name **is** the model id served by `/v1/models`.
- Primary model: `mlx-community/Qwen4-35B-A3B-oQ4e-mtp` (MoE ~35B total /
  3.8B active + PLE, multimodal, 1M native context, Apache-2.0; ~35 GB oQ4e
  mixed precision with the MTP head). Download with
  `hf download <repo> --local-dir ~/.omlx/models/<dir>`. It needs
  `trust_remote_code` (tokenizer code ships in the repo). The plain
  `Qwen4-35B-A3B-4bit` checkpoint has **no `mtp.*` weights**, so MTP can't
  run on it.
- Per-model settings live in `~/.omlx/model_settings.json`
  (`{"version": 4, "models": {"<model-id>": {...}}}`), with keys such as
  `temperature`, `top_p`, `top_k`, `min_p`, `presence_penalty`,
  `repetition_penalty`, `mtp_enabled` (Lightning MTP; supports `qwen4_moe`),
  `thinking_budget_enabled` / `thinking_budget_tokens` (forces `</think>`;
  this is the loop guard), and `trust_remote_code`. A running server holds
  these in memory, so restart it after editing (`omlx restart`).
- Qwen4 chat template: `reasoning_effort` in `xhigh|high|low|off`, default
  `high`. Its KV cache is cheap: 10 of the 40 layers use full attention
  (2 KV heads × 256 dims), about 20–23 KB/token, so 256K ≈ 5 GiB.
- oMLX daemon mode (`omlx start`) runs zero-config defaults; the paged SSD
  KV cache and hot-cache sizing are only passed in `--foreground` mode
  (`omlx serve --paged-ssd-cache-dir ... --hot-cache-max-size ...`). Don't
  assume daemon mode inherits foreground flags.
- oMLX **refuses non-loopback binds (`--host 0.0.0.0`) without
  `--api-key`**. Auth is on for **all** clients by default:
  `bin/setup-omlx.sh` keeps one key in both `~/.omlx/api-key` (mode `0600`)
  and `~/.omlx/settings.json` (`auth.api_key`, with
  `skip_api_key_verification=false` and
  `allow_unauthenticated_inference=false`). With a key set, loopback
  requests need it too. Scripts send `Authorization: Bearer <key>` on every
  API call (health checks included). OpenCode gets
  `"apiKey": "{file:$HOME/.omlx/api-key}"`, never the literal key.
- Background servers the script starts itself are tracked with a pidfile
  (`~/.omlx/omlx-serve.pid`) and a matching `--stop` flag; brew-service
  lifecycles (`omlx start/stop`) are separate and must not be conflated.

## Verification

- No test framework in this repo. Minimum bar before claiming a script
  works:
  - `bash -n bin/<script>.sh` (syntax)
  - `bin/<script>.sh --help` renders correctly
  - For config-merging logic: exercise the exact `jq` pipeline against a
    temp copy of a realistic config and verify key preservation +
    idempotency (`diff` the double-merged result).
- `shellcheck` is not installed by default; if available, run it and fix
  findings.
- End-to-end runs (brew install, multi-GB downloads, serving) mutate the
  user's machine — ask before executing them, and report what was verified
  versus not.

## Git conventions

- Default branch is `main`; there is no established feature-branch or PR
  workflow yet. Leave changes in the working tree unless the user asks to
  commit; when committing, use concise imperative messages and never
  force-push.