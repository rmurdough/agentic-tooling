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
- Primary model: `mlx-community/Qwen4-35B-A3B-4bit` (MoE ~35B total / 3.8B
  active + PLE, multimodal, 1M native context, Apache-2.0). Download with
  `hf download <repo> --local-dir ~/.omlx/models/<dir>`.
- oMLX daemon mode (`omlx start`) runs zero-config defaults; the paged SSD
  KV cache and hot-cache sizing are only passed in `--foreground` mode
  (`omlx serve --paged-ssd-cache-dir ... --hot-cache-max-size ...`). Don't
  assume daemon mode inherits foreground flags.
- oMLX **refuses non-loopback binds (`--host 0.0.0.0`) without
  `--api-key`**. Any script that exposes the server must enforce a key:
  generate once with `openssl rand -hex 32`, store at `~/.omlx/api-key`
  (mode `0600`), reuse on later runs, and send it as
  `Authorization: Bearer <key>` on all API calls (health checks included).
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