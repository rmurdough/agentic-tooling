# agentic-tooling

Shell scripts for building local agentic-coding setups — on Apple Silicon
Macs or an NVIDIA DGX Spark.

Two toolchains, same goal: serve **Qwen4-35B-A3B** locally and use it as a
backend for **[OpenCode](https://opencode.ai)** — no cloud API required.

- **Mac track (oMLX):** the MLX checkpoint (oQ4e, with MTP head) at a 256K
  context window on one Mac.
- **DGX Spark track (vLLM):** the NVFP4 checkpoint (with MTP head) at a
  **512K context window**, tuned for two users running OpenCode sub-agents —
  community-measured at ~400 tok/s aggregate across 16 concurrent streams
  on one Spark.

## Requirements

### Mac track (oMLX)

- Apple Silicon Mac (M1–M5), macOS 15 (Sequoia) or newer
- [Homebrew](https://brew.sh)
- Full Xcode with the Metal toolchain (optional but strongly recommended —
  oMLX's native Qwen4 kernels are required for fast inference; without them
  Qwen4 falls back to much slower generic paths)
- `jq` (for OpenCode config merging), `curl`
- ~35 GB free disk for the model, plus ~48 GB+ unified memory recommended
  (comfortable on 64 GB+)

### DGX Spark track (vLLM)

- NVIDIA DGX Spark (GB10, 128 GB unified memory) running DGX OS — Docker
  and the NVIDIA driver ship with it
- ~70 GB free disk on the Spark (model ~41.3 GiB + container image +
  kernel JIT cache)
- On each user machine: `jq` (for OpenCode config merging), `curl`, and a
  copy of the shared API key

## Quick start

### Mac (oMLX)

```bash
bin/setup-omlx.sh              # install oMLX (+ native Metal kernels), enable API-key auth
bin/run-qwen4.sh --smoke       # download Qwen4, tune it, start server, wire up OpenCode, test

# use it:
opencode --model omlx/Qwen4-35B-A3B-oQ4e-mtp
```

### DGX Spark (vLLM)

```bash
# On the Spark, once:
bin/spark-setup-qwen4.sh              # state dir, HF CLI venv, shared API key, vLLM image
bin/spark-run-qwen4.sh --smoke        # download Qwen4 NVFP4, start server, test

# Optional — token-stats web dashboard (Prometheus + Grafana):
bin/spark-setup-monitoring.sh         # then open http://<spark>:3000

# Optional — Hermes Agent server (phone/laptop agent clients):
bin/spark-setup-hermes.sh               # connect per the printed steps

# On each user machine, wire OpenCode to the Spark:
scp <user>@<spark>:~/.spark-qwen4/api-key ~/.spark-qwen4/api-key
chmod 600 ~/.spark-qwen4/api-key
bin/wire-opencode-spark.sh --host <spark-ip>

# use it:
opencode --model spark/Qwen4-35B-A3B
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

### `bin/spark-setup-qwen4.sh`

One-time setup of the DGX Spark itself (run on the Spark, not a client).

- Preflight checks: Linux (DGX OS), `nvidia-smi`, Docker daemon, ≥ 70 GiB
  free disk, `python3`
- Creates `~/.spark-qwen4/{models,logs,vllm-cache}` and a virtualenv
  holding the Hugging Face CLI (nothing is installed system-wide)
- Generates (or adopts) one shared API key at `~/.spark-qwen4/api-key`
  (mode `0600`); every client — loopback included — must send it as a
  Bearer token
- Pulls `vllm/vllm-openai:qwen4-arm64-cu132` if not present
- Idempotent: re-running reuses directories, key, and image

| Env var | Default | Purpose |
|---|---|---|
| `SPARK_HOME` | `~/.spark-qwen4` | State directory on the Spark |
| `IMAGE` | `vllm/vllm-openai:qwen4-arm64-cu132` | vLLM container image (mutable tag; pin a digest to freeze it) |
| `MIN_DISK_GIB` | `70` | Abort below this much free disk |

### `bin/spark-run-qwen4.sh`

Downloads **`GBNetwork/Qwen4-35B-A3B-NVFP4`** (~41.3 GiB; the v2
checkpoint recalibrated on 524K tokens — the `HisyamN/...` name redirects
to it) and serves it through vLLM in Docker, with the settings the DGX
Spark community measured as optimal on GB10 for agentic multi-user load:

| Setting | Value | Why |
|---|---|---|
| `--max-model-len` | `524288` (512K) | The model is 1M native; the v2 checkpoint is recalibrated at exactly 524K tokens |
| `--kv-cache-dtype` (+ indexer) | `fp8` | ~3.1M-token KV pool — about 6× a full 512K request in flight, more with shorter sub-agent sessions |
| `--engram-config` | `{"cpu_offload":false}` | Keeps the 20B-param n-gram (PLE) table in the GPU pool; nearly doubles KV cache vs host offload |
| `--speculative-config` | MTP, K=2, NVFP4 draft head, dynamic K=2→1 | ~1.6–2× decode; dynamic draft length drops to K=1 at 5+ streams (+8–9% aggregate at ×16) — built for sub-agent fan-out |
| `--enable-prefix-caching` | on | Sub-agents resend long shared prompts; cached prefixes cut TTFT dramatically |
| `--max-num-seqs` / `--max-num-batched-tokens` | `16` / `8192` | Two users plus sub-agent bursts; 8K prefill chunks lift cold prefill 17–24% |
| `--async-scheduling-depth` | `3` | +24% aggregate at 8 streams |
| `--gpu-memory-utilization` | `0.72` | Tested budget with the GPU-resident n-gram table; ~29 GiB host RAM stays free |
| `--cpuset-cpus` | `5-9,15-19` | Pins to the Spark's 10 Cortex-X925 P-cores: 33–56% lower TTFT |
| tool/reasoning parsers | `qwen4` | Native tool calling + thinking output for OpenCode |
| `--tokenizer-mode` | `qwen4` | Matches NVIDIA's official recipe and the checkpoint card |

Measured on one Spark (community recipe, stock image): ~74 tok/s single
stream (67 ms TTFT), ~89 tok/s median code, **~412 tok/s aggregate at 16
streams**, ~7,000 tok/s cold prefill.

Cross-checked against NVIDIA's official recipe
([`NVIDIA/local-ai-inference-recipes`](https://github.com/NVIDIA/local-ai-inference-recipes),
`qwen/qwen4-35b-a3b/dgx-spark/linux/vllm/128gb/nvfp4` — marked
experimental) and the vLLM project's
[DGX Spark recipe](https://recipes.vllm.ai/Qwen/Qwen4-35B-A3B.md?hardware=dgx_spark_gb10&variant=nvfp4):
same architecture (vLLM in Docker, FP8 KV, MTP spec decode with NVFP4
draft head, prefix caching, GPU-resident n-gram table). Deliberate deltas
from the official ones: 16 seqs instead of their 8 (two users +
sub-agents), dynamic MTP K=2→1 instead of static K=3, `GPU_UTIL 0.72`
(measured with the GPU-resident table), and FP8 KV on the stock image —
the official NVFP4-KV path needs unreleased nightly builds.

The container runs `--restart unless-stopped` (survives daemon restarts;
re-enable Docker's service to survive reboots). Re-running while the API
is up reuses the running server; after changing settings, run `--stop`
then re-run.

| Flag | Effect |
|---|---|
| *(none)* | Download if needed, start (or reuse) the server |
| `--smoke` | Send one test chat completion after the API is up |
| `--stop` | Stop and remove the server container |
| `--logs` | Follow the container log (`docker logs -f`) |
| `--print-cmd` | Print the full `docker run` command without running it |
| `--no-download` | Skip the model download step |
| `--help` | Full usage |

| Env var | Default | Purpose |
|---|---|---|
| `MODEL_REPO` / `MODEL_REV` | `GBNetwork/Qwen4-35B-A3B-NVFP4` / latest | Checkpoint to download (NVIDIA's official recipe uses `RadixArk/Qwen4-35B-A3B-NVFP4`; `nvidia/Qwen4-35B-A3B-NVFP4` is the official non-Spark-tuned one) |
| `IMAGE` / `CONTAINER_NAME` | `vllm/vllm-openai:qwen4-arm64-cu132` / `qwen4` | Container image / name |
| `PORT` / `SERVED_MODEL_NAME` | `8000` / `Qwen4-35B-A3B` | API port / model id advertised (must match the wire script's `--model`) |
| `CONTEXT_TOKENS` | `524288` | Max model length (1M native) |
| `GPU_UTIL` | `0.72` | vLLM memory budget fraction |
| `MAX_NUM_SEQS` / `MAX_BATCHED_TOKENS` / `ASYNC_DEPTH` | `16` / `8192` / `3` | Concurrency, prefill chunk, scheduling depth (`ASYNC_DEPTH=0` drops the flag) |
| `MTP_TOKENS` / `MTP_DYNAMIC` | `2` / `1` | Draft tokens (`0` disables spec decoding) / dynamic K=2→1 at 5+ streams |
| `DRAFT_HEAD_QUANT` | `nvfp4` | Draft lm_head quantization: `nvfp4`, `fp8`, or `none` |
| `ENGRAM_OFFLOAD` | `gpu` | n-gram table residency: `gpu`, `cpu`, or `disk` |
| `PIN_PCORES` / `CPUSET_CPUS` | `1` / `5-9,15-19` | P-core pinning (skipped when the host has < 20 CPUs) |
| `FLASHINFER_AUTOTUNE` | `1` | Kernel autotune on first start (cached afterwards). `0` = what the official recipes use — faster first start |
| `EXTRA_VLLM_ARGS` | *(empty)* | Extra vLLM flags, word-split |
| `READY_TIMEOUT` | `1800` | Seconds to wait for the API (first start compiles kernels) |

### `bin/wire-opencode-spark.sh`

Run on **each user machine** (macOS or Linux; bash 3.2-safe). Registers
the Spark's server as the `spark` provider in
`~/.config/opencode/opencode.json`:

- Checks `GET /v1/models` with the shared Bearer key first and refuses to
  touch config when the server is unreachable or doesn't advertise the
  model (`--skip-check` to override)
- Merges with `jq` (timestamped backup, idempotent, preserves all existing
  keys); the model is exposed at a **512K context window** (524288 /
  491520 input / 32768 output, tools + image input)
- The API key is referenced as `"apiKey": "{file:...}"`, so the secret is
  never copied into `opencode.json`

| Flag | Default | Purpose |
|---|---|---|
| `--host H` | *(required unless `SPARK_HOST`)* | Spark address (LAN IP, mDNS name, or Tailscale address) |
| `--port N` | `8000` | API port |
| `--model NAME` | `Qwen4-35B-A3B` | Model id the server advertises |
| `--context N` | `524288` | Context window advertised to OpenCode |
| `--api-key-file F` | `~/.spark-qwen4/api-key` | Shared key file to reference |
| `--skip-check` | off | Skip the API reachability check |

Env overrides: `SPARK_HOST`, `SPARK_PORT`, `SPARK_MODEL`, `SPARK_CONTEXT`,
`SPARK_API_KEY_FILE`, `OPENCODE_CONFIG` (for testing).

Both users share the one API key. To rotate it: delete
`~/.spark-qwen4/api-key` **on the Spark**, re-run `bin/spark-setup-qwen4.sh`
there, then `bin/spark-run-qwen4.sh --stop && bin/spark-run-qwen4.sh`,
re-copy the key to every machine, and re-run the wire script. (The
monitoring stack needs no re-wiring — stock vLLM leaves `/metrics`
key-free.)

**Tailscale addressing:** pass the Spark's tailnet address to `--host` —
its MagicDNS name (`<hostname>.<tailnet>.ts.net`) or its `100.x` IP — and
the same `spark` provider works at home and away. This machine must be
signed in to the tailnet; the script's reachability check verifies it
before touching config.

### `bin/spark-setup-monitoring.sh`

Optional. Runs the standard vLLM monitoring stack — **Prometheus +
Grafana** — as Docker containers on the Spark, so token throughput,
TTFT, KV cache pressure, and queue depth can be watched from a web UI:

- Writes `~/.spark-qwen4/monitor/prometheus.yml`, which scrapes the
  vLLM `/metrics` endpoint (port 8000). Stock vLLM only requires the API
  key on `/v1/*` paths — `/metrics` is open — so no secret is stored in
  the config; the script probes `/metrics` at the end and warns if a
  build ever differs
- Downloads the official vLLM Grafana dashboards
  (`performance_statistics.json`, `query_statistics.json`) into
  `~/.spark-qwen4/monitor/dashboards/` (skipped if present;
  `DASHBOARD_BASE_URL` overrides the source) and provisions the
  Prometheus datasource + dashboard provider into Grafana, so the
  "vLLM" folder works out of the box
- Runs `qwen4-prometheus` (metrics kept in the `qwen4-prometheus-data`
  volume) and `qwen4-grafana` (admin password generated once into
  `monitor/grafana-admin-password`, mode `0600`)
- Idempotent: healthy containers are reused; a container is recreated
  when its generated config changed (e.g. after a port change). `--stop`
  keeps the data volumes

| Flag | Effect |
|---|---|
| *(none)* | Set up (or refresh) the monitoring stack |
| `--stop` | Stop and remove both containers (data volumes are kept) |
| `--logs` | Follow the Grafana log (`docker logs -f`) |
| `--print-cmd` | Print the `docker run` commands without running them |
| `--help` | Full usage |

| Env var | Default | Purpose |
|---|---|---|
| `SPARK_HOME` | `~/.spark-qwen4` | State directory on the Spark |
| `VLLM_PORT` / `PROM_PORT` / `GRAFANA_PORT` | `8000` / `9090` / `3000` | Ports to scrape / serve |
| `PROM_IMAGE` / `GRAFANA_IMAGE` | `prom/prometheus:latest` / `grafana/grafana:latest` | Container images (mutable tags) |
| `PROM_CONTAINER` / `GRAFANA_CONTAINER` | `qwen4-prometheus` / `qwen4-grafana` | Container names |
| `SCRAPE_INTERVAL` / `PROM_RETENTION` | `5s` / `15d` | Scrape cadence / metrics retention |
| `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD` | `admin` / generated | Grafana login (env password is not written to a file) |
| `DASHBOARD_BASE_URL` | official vLLM dashboards (vllm repo, `main`) | Where the dashboard JSONs are fetched from |

### `bin/spark-setup-hermes.sh`

Optional. Runs [Hermes Agent](https://github.com/NousResearch/hermes-agent)
as an always-on server on the Spark from the official Docker image
(`nousresearch/hermes-agent`, arm64 included), serving the local Qwen4
model, so the Hermes Mobile app, a browser, or the CLI/TUI can connect from
your phone and laptop. Hermes is CPU/RAM only (zero GPU) — it does not
compete with vLLM.

**One invocation sets up one instance** (container). Each instance gets its
own data directory (mounted at `/opt/data`), webapp port, Tailscale Serve
HTTPS port, and Nous sign-in — whoever completes the device-code sign-in
owns that instance, so each webapp admits exactly one account. To serve a
second person, run the script again with that person's instance parameters
overridden. The container is the isolation boundary between people:
separate processes, separate filesystems, shared kernel.
`--restart unless-stopped` brings every instance back at boot; the image is
stateless, so `docker pull` + recreate is the upgrade path (data dirs are
kept).

**Two people, one Spark** — run the script once per person:

```bash
# you (defaults: container 'hermes', data ~/.hermes, webapp 9120, serve 9440)
bin/spark-setup-hermes.sh

# a second person — override all four instance parameters
HERMES_NAME=hermes-guest HERMES_DATA_DIR=~/.hermes-guest \
WEBAPP_PORT=9121 HERMES_SERVE_PORT=9441 bin/spark-setup-hermes.sh
```

The four instance parameters (`HERMES_NAME`, `HERMES_DATA_DIR`,
`WEBAPP_PORT`, `HERMES_SERVE_PORT`) must differ between instances; the rest
are shared. Each run completes its own Nous device-code sign-in.

**Qwen4 speed levers:** the script also sets the reasoning-effort tuning
keys: `agent.reasoning_effort` defaults to `low` instead of the Qwen4
template's `high` (which spends tens of seconds thinking per turn on a
local model), and the auxiliary side tasks — context compression at
`low`, vision at `none` — so they don't burn the same GPU on extra
thinking. Accepted values are `none|low|high|xhigh` (Hermes'
`minimal`/`medium`/`max`/`ultra` are rejected by the Qwen4 chat
template). Each is env-overridable (table below); setting one to empty
leaves that key unmanaged (the script never writes it). Raise the main
effort for hard tasks: `HERMES_REASONING_EFFORT=xhigh
bin/spark-setup-hermes.sh`.

- Preflight: Linux on the Spark, Docker + a responsive daemon, the shared
  API key from `bin/spark-setup-qwen4.sh`, and (default mode) Tailscale
  installed + signed in. A down vLLM is a warning, not a failure — start
  it later with `bin/spark-run-qwen4.sh` and the setup stays valid. It
  refuses to start a container whose webapp port is already taken (a
  leftover host-installed gateway would collide — see the migration note
  in `--help`)
- Per instance: runs the container (host networking, `HERMES_UID`/
  `HERMES_GID` matched to the data-dir owner), points the model slot at
  the local vLLM (`provider: custom`, `base_url: http://127.0.0.1:
  $VLLM_PORT/v1`, the model id probed from the live `/v1/models`, the
  shared API key; only changed keys are written via `hermes config set`
  inside the container), enables the webapp (the renderer is baked into
  the image — nothing to build), signs in to Nous via the device-code
  flow (open the printed URL in any browser — that person's account),
  exposes the webapp, and registers the sign-in callback
- Idempotent: re-running for an already-configured instance is a strict
  no-op — no pull, no container churn, no config writes, no sign-in
  re-runs, no restarts

**Connect from your phone or laptop** (the setup prints the URL):

1. Sign in to Tailscale on the device.
2. Browser: open the printed URL — `https://<machine>.<tailnet>.ts.net:9440`
   for the default instance. Hermes Mobile → *Connect to a Self-Hosted
   Server* → *Direct* works with the **portless 443 URL** the app
   documents; on a non-443 serve port use the browser, or set
   `HERMES_SERVE_PORT=443` for the portless URL.
3. Sign in with the Nous account that instance was set up with (free; no
   subscription needed for self-hosted), then pair push notifications
   under *Settings → Notifications*.
4. Laptop: a browser at the same URL, or `docker exec -it <HERMES_NAME> bash`
   on the Spark for the CLI/TUI inside the container.

Logs: `docker logs <HERMES_NAME>` (gateway + supervised webapp output).

**Migration from a host install:** stop and disable the old gateway first —
`hermes gateway stop -y`, `hermes gateway uninstall`, and
`loginctl disable-linger $USER` if you enabled linger. The containers use no
Linux users, so any helper account you made for a host install can go
(`sudo userdel -r <user>`). The default instance is stored in `~/.hermes`
(the same dir a host install uses); for a clean reset, remove it first. If
an old host-era Tailscale Serve route exists (443 → 9120), remove it:
`tailscale serve status` to inspect, then `tailscale serve --https=443 off`.

| Flag | Effect |
|---|---|
| *(none)* | Set up (or refresh) one instance in Tailscale mode |
| `--remote-access direct` | Plain-HTTP tailnet/LAN mode instead of Tailscale (`hermes webapp register --lan`, webapp bound `0.0.0.0`); use only on a private network such as your own WireGuard VPN/tailnet — the Mobile app is only documented over HTTPS tunnels |
| `--stop` | Stop this instance (the one named by `HERMES_NAME`; data is kept; start again by re-running) |
| `--help` | Full usage |

| Env var | Default | Purpose |
|---|---|---|
| `HERMES_NAME` | `hermes` | **Instance** container name |
| `HERMES_DATA_DIR` | `~/.hermes` | **Instance** data dir, mounted at `/opt/data` |
| `WEBAPP_PORT` | `9120` | **Instance** webapp port |
| `HERMES_SERVE_PORT` | `9440` | **Instance** Tailscale Serve HTTPS port (`443` = portless URL) |
| `SPARK_HOME` | `~/.spark-qwen4` | State dir holding the shared API key |
| `VLLM_PORT` | `8000` | Qwen4 vLLM API port (must match `spark-run-qwen4.sh`'s `PORT`) |
| `HERMES_MODEL` | `Qwen4-35B-A3B` | Model id used when `/v1/models` cannot be probed |
| `API_KEY_FILE` | `$SPARK_HOME/api-key` | Shared key file |
| `HERMES_IMAGE` | `nousresearch/hermes-agent:stable` | Container image (mutable tag) |
| `REMOTE_ACCESS` | `tailscale` | `tailscale` or `direct` — same value as the flag |
| `HERMES_REASONING_EFFORT` | `low` | **Tuning** `agent.reasoning_effort` — Qwen4 speed lever; `none`/`low`/`high`/`xhigh` only, empty = unmanaged |
| `HERMES_AUX_COMPRESSION_EFFORT` | `low` | **Tuning** reasoning effort for the context-compression side task |
| `HERMES_AUX_VISION_EFFORT` | `none` | **Tuning** reasoning effort for the vision side task |

The four **instance** vars are the ones you override per run; the rest are
shared. Prerequisites: Docker running on the Spark (DGX OS ships it), a
free Nous account **per person**, and Tailscale installed + signed in on
the Spark and on every client device (default mode). Note: the vLLM API key
is written into each instance's `config.yaml` — when you rotate the key,
update every instance's data dir.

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

## DGX Spark notes

- **Reasoning effort:** Qwen4 thinks by default. Per request, control it
  with `chat_template_kwargs: {"reasoning_effort": "none|low|high|xhigh"}`
  (`medium` is rejected by the template). Unlike the oMLX track, vLLM has
  no server-side thinking-budget loop guard — if a session starts
  deliberating in circles, lower the effort client-side.
- **Prefill expectations:** cold prefill runs ~7,000 tok/s, so a full 512K
  prompt takes roughly a minute to ingest the first time; prefix caching
  makes follow-up turns and sub-agents that reuse the prompt dramatically
  faster. The first few long prompts after a start run at about half speed
  until caches warm.
- **Two users + sub-agents:** both machines share one endpoint and one API
  key. The FP8 KV pool holds ~3.1M tokens — about 6× two full-length 512K
  sessions, or many more shorter sub-agent sessions (vLLM pages KV and
  queues beyond `--max-num-seqs 16`).
- **Monitoring:** `bin/spark-setup-monitoring.sh` runs Prometheus +
  Grafana on the Spark (web UI at `http://<spark>:3000`, login `admin` +
  the generated password): token throughput, latency, KV cache usage, and
  queue depth over time. vLLM exposes the raw metrics at
  `http://<spark>:8000/metrics` either way.
- **Troubleshooting:** `bin/spark-run-qwen4.sh --logs` (or
  `docker logs -f qwen4`). If the engine crash-loops, the script prints the
  last log lines — common causes are `GPU_UTIL` too high for what else is
  loaded, or `CONTEXT_TOKENS` above what the KV pool supports. If remote
  clients can't connect, check the Spark's firewall (e.g.
  `sudo ufw allow 8000/tcp`).

## Repository layout

```
bin/            executable scripts (one concern per script)
AGENTS.md       conventions for AI agents and contributors
```

See `AGENTS.md` for script style, OpenCode config schema, and verification
expectations.