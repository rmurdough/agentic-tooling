# AGENTS.md

Guidance for AI agents (and humans) working in this repository.

## Project purpose

`agentic-tooling` is a small collection of shell scripts for building local
agentic-coding setups. Two toolchains serve **Qwen4-35B-A3B** into
**OpenCode**:

- **Mac track:** **oMLX** (MLX inference server) on Apple Silicon, oQ4e
  checkpoint, 256K context.
- **DGX Spark track:** **vLLM** (Docker) on NVIDIA DGX Spark (GB10, DGX
  OS), NVFP4 checkpoint, 512K context tuned for two users running
  sub-agents.

## Repository layout

```
bin/            executable shell scripts, one concern per script
                Mac track:    setup-omlx.sh, run-qwen4.sh
                Spark track:  spark-setup-qwen4.sh, spark-run-qwen4.sh,
                              spark-setup-monitoring.sh,
                              spark-setup-hermes.sh,
                              wire-opencode-spark.sh
README.md       user-facing documentation
AGENTS.md       this file
```

New scripts go in `bin/`, are named `<verb>-<noun>.sh` (kebab-case), and are
committed with the executable bit set (`chmod +x`). Scripts that run on the
Spark itself carry a `spark-` prefix. Update `README.md` in the same change
when adding or altering a script's behavior or flags. `AGENTS.md` holds repo
conventions only — user-facing usage, flags, and prerequisites live in
`README.md` and script header blocks; don't duplicate them here.

## Platform constraints

- **Two platforms, one per track.** The oMLX track is macOS/Apple Silicon
  only (preflight `uname -s == Darwin` and `uname -m == arm64`); the Spark
  track runs on the Spark itself (preflight `uname -s == Linux`; aarch64
  expected — warn, don't die, on other architectures). Keep those checks:
  every script must die with an actionable message on the wrong platform.
- Package managers: Homebrew for the Mac track. The Spark track installs
  nothing system-wide (DGX OS ships Docker + the NVIDIA driver; the HF CLI
  lives in a venv under `$SPARK_HOME`).
- No Python/Node code lives in this repo; scripts may *require* external
  CLIs (`brew`, `curl`, `jq`, `docker`, `nvidia-smi`, `hf`, `omlx`) but must
  check for them and fail with an actionable message.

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
- **bash 3.2 compatibility:** scripts that run on macOS (`setup-omlx.sh`,
  `run-qwen4.sh`, `wire-opencode-spark.sh`) must work under macOS
  `/bin/bash` 3.2, where `"${possibly_empty_array[@]}"` fails under
  `set -u`. Use the guarded expansion `${arr[@]+"${arr[@]}"}` for any array
  that may be empty — in *all* scripts, for consistency. Related gotcha:
  an inline `{ ...; }` group must have `;` (or a newline) before the
  closing `}` (`{ a; b; }`); without it bash parses `}` as an argument to
  the last command and the group never closes (fails far away, at the next
  `done`/`fi`/EOF).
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
- The Spark track registers the same schema under the `spark` provider key
  (`bin/wire-opencode-spark.sh`), pointed at the Spark's LAN or Tailscale
  address instead of localhost.

## DGX Spark track conventions

- Scripts run **on the Spark** (`spark-setup-qwen4.sh`,
  `spark-run-qwen4.sh`, `spark-setup-monitoring.sh`,
  `spark-setup-hermes.sh`);
  `wire-opencode-spark.sh` runs on each user's machine and merges that
  machine's OpenCode config.
- State dir `$SPARK_HOME` (default `~/.spark-qwen4`): `models/`, `logs/`,
  `vllm-cache/` (mounted as the container's `/root/.cache` — keeps
  FlashInfer JIT + autotune across restarts), `venv/` (HF CLI), `api-key`,
  `monitor/` (Prometheus config, Grafana provisioning + dashboards,
  Grafana admin password — created by `spark-setup-monitoring.sh`).
- Hermes Agent (`bin/spark-setup-hermes.sh`) runs as a **Docker container**
  from the official image (`nousresearch/hermes-agent`, `--restart
  unless-stopped`, host networking) — not a host install. **One invocation
  sets up one instance**; a second person is just a second run with
  `HERMES_NAME` / `HERMES_DATA_DIR` / `WEBAPP_PORT` / `HERMES_SERVE_PORT`
  overridden (defaults: `hermes`, `~/.hermes`, 9120, 9440 — all four must
  differ between instances). The data dir (mounted at `/opt/data`) is the
  state; keeping it under the host home is a deliberate divergence from
  `$SPARK_HOME` (upstream assumes it). The container is the isolation
  boundary between people; each instance signs in with its own Nous
  account, so each webapp admits exactly one. The vLLM API key is written
  into each instance's config — rotate them together.
- One shared API key (`$SPARK_HOME/api-key`, mode `0600`,
  `openssl rand -hex 32`), passed to vLLM as `-e VLLM_API_KEY`; every
  client sends `Authorization: Bearer <key>` — same convention as the oMLX
  track. Rotate by deleting the key, re-running setup + run on the Spark,
  then re-copying to every client machine.
- The server is a Docker container (default name `qwen4`): `--network
  host`, `--restart unless-stopped`, `--ipc=host`, log rotation via
  `--log-opt`, memlock/stack ulimits + `SAFETENSORS_FAST_GPU=1` +
  `VLLM_WORKER_MULTIPROC_METHOD=spawn` (NVIDIA-recipe container defaults).
  Idempotency = reuse the running server when the API answers
  200 with the stored key; otherwise `docker rm -f` and recreate. `--stop`
  removes it. There is no pidfile — the container name is the handle.
- Monitoring (optional): `bin/spark-setup-monitoring.sh` runs Prometheus +
  Grafana as containers on the Spark (`qwen4-prometheus` / `qwen4-grafana`,
  host network; state under `$SPARK_HOME/monitor/`, metrics in the
  `qwen4-prometheus-data` / `qwen4-grafana-data` volumes). Prometheus
  scrapes the vLLM `/metrics` endpoint — stock vLLM only requires the API
  key on `/v1/*` paths, so no key is stored in the monitoring config (the
  script probes `/metrics` and warns otherwise). Grafana's admin password
  is generated once into `$SPARK_HOME/monitor/grafana-admin-password`
  (mode `0600`).
- Image: `vllm/vllm-openai:qwen4-arm64-cu132` (official, stock, no
  patches; mutable tag — pin a digest to freeze it). Default model:
  `GBNetwork/Qwen4-35B-A3B-NVFP4` (v2, 41.27 GiB, `modelopt_mixed`,
  recalibrated on 524K tokens; the `HisyamN/...` name redirects to it).
  Official alternative: `nvidia/Qwen4-35B-A3B-NVFP4` (46.88 GB, not
  Spark-tuned — MTP/spec-decode flags may need adjusting for it).
- Tuned defaults (recipe-measured on GB10; full table in README): 512K
  context, FP8 KV + FP8 indexer KV, GPU-resident PLE table
  (`--engram-config '{"cpu_offload":false}'`), MTP spec decode K=2 with
  NVFP4 draft head + dynamic K=2→1 at 5+ streams, prefix caching on,
  `--tokenizer-mode qwen4`, `--max-num-seqs 16`,
  `--max-num-batched-tokens 8192`,
  `--async-scheduling-depth 3`, `--gpu-memory-utilization 0.72`, P-core
  pinning `--cpuset-cpus 5-9,15-19` (only when the host has ≥ 20 CPUs).
- Official-recipe provenance (check before changing defaults): NVIDIA's
  `NVIDIA/local-ai-inference-recipes` `qwen/qwen4-35b-a3b/dgx-spark/linux/vllm/128gb/nvfp4`
  (RadixArk ckpt, `--max-num-seqs 8`, static MTP K=3, `--moe-backend
  marlin`, eval-only, marked experimental) and vLLM's `recipes.vllm.ai`
  `dgx_spark_gb10`/`nvfp4` (RedHatAI ckpt, NVFP4 KV — nightly images
  only). Our deltas from those (16 seqs, dynamic K=2→1, `GPU_UTIL
  0.72`, FP8 KV on the stock image) are GB10 measurements with the
  default checkpoint; keep them traceable.
- vLLM parsers are `qwen4` for both `--tool-call-parser` and
  `--reasoning-parser`; tokenizer mode is also `qwen4`. Reasoning effort
  values are `none|low|high|xhigh` — **`medium` is rejected** by the
  template (note this differs from oMLX, which uses `off`). vLLM has no
  server-side thinking-budget loop guard; don't invent one.
- Keep every server knob overridable via env (all documented in the run
  script's header); `EXTRA_VLLM_ARGS` is the escape hatch. When changing a
  default, keep it recipe-traceable — cite the measurement in the header
  and README.

## Qwen4 on NVIDIA (Spark track facts, keep current)

- Architecture (both tracks): 35B MoE (~3B active) + 20B-param n-gram
  (PLE/Engram) table + 2B MTP head; hybrid attention — 30× Gated DeltaNet
  + 10× full QSA attention — which is why the KV cache is cheap; 1M
  native context; multimodal (vision encoder kept BF16 in NVFP4 quants).
- `GBNetwork/Qwen4-35B-A3B-NVFP4` v2: routed experts NVFP4 W4A4 (group
  16), attention/shared experts + MTP draft layer MXFP8 (group 32), PLE
  table FP8 E4M3, lm_head/embeddings/vision BF16; 41.27 GiB on disk,
  ~45 GiB resident; calibration corpus 524,288 tokens.
- Measured on one Spark with stock `vllm/vllm-openai:qwen4-arm64-cu132`
  and the tuned flags: ~74 tok/s single stream (67 ms TTFT), ~89 tok/s
  median code, ~412 tok/s aggregate at 16 streams, ~7,000 tok/s cold
  prefill, ~3.1M-token FP8 KV pool at `gpu_memory_utilization 0.72`
  (≈ 6× a full 512K request in flight).
- The NVFP4 **KV cache** path (`--kv-cache-dtype nvfp4`) needs custom
  GB10/SM121 FlashInfer kernel builds (experimental, not in the stock
  image) — the stock-image default here is FP8 KV. Don't add NVFP4 KV to
  these scripts without that build.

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
- Spark-track specifics (run on macOS where noted; the Spark itself is a
  separate machine):
  - `spark-setup-qwen4.sh`, `spark-run-qwen4.sh`,
    `spark-setup-monitoring.sh`, and `spark-setup-hermes.sh` must die at the
    platform preflight when run on macOS (exit 1, "must run on the Spark"
    message).
  - `wire-opencode-spark.sh` merge logic: exercise with
    `OPENCODE_CONFIG=<temp>` + `SPARK_API_KEY_FILE=<temp>` + `--skip-check`
    against a realistic config; verify preservation (`jq -cS
    'del(.providers.spark)'` equals the pre-merge normalization),
    idempotency (re-run: no change, no new backup), and the update path
    (changed `--host` rewrites only the spark block).
  - `spark-run-qwen4.sh` speculative-config construction: extract the
    build lines and validate the output with `python3 -m json.tool`
    across `MTP_TOKENS` (0/2) and `DRAFT_HEAD_QUANT` (nvfp4/none)
    variants.
  - `spark-setup-monitoring.sh`: `bash -n` + `--help` + the macOS
    preflight die; exercise the generated `prometheus.yml` / Grafana
    provisioning YAMLs and the `--print-cmd` docker commands (fake
    `uname` + temp `SPARK_HOME`, or extract the build lines), confirm the
    dashboards download and parse as JSON, and re-run for idempotency
    (no rewrites, no new password). End-to-end (image pulls, container
    creation) runs on the Spark — ask the user first.
  - `spark-setup-hermes.sh`: `bash -n` + `--help` + the macOS preflight
    die; exercise the flow with a stub harness (fake `docker`/`hermes`/
    `tailscale`/`curl`/`uname`/`hostname`, sandboxed `HOME`) asserting
    call order and idempotency (re-run: no pull, no container churn, no
    config writes, no sign-in re-runs, no restarts).
  - End-to-end (model download, `docker run`, serving) can only run on
    the Spark — ask the user before executing anything there, and report
    what was verified on macOS versus what still needs the Spark.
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