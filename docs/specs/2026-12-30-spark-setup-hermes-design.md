# Design: `bin/spark-setup-hermes.sh` — Hermes Agent server on the DGX Spark

Date: 2026-12-30 · Status: draft for user review · Size: small (one script + docs)

## Intent and why

Run **Nous Research's Hermes Agent** as an always-on server on the DGX Spark,
serving the local **Qwen4 vLLM** model, so Hermes clients (Mobile app, Desktop
app, browser webapp, CLI/TUI) connect to one gateway on the same box. This
completes the repo's Spark stack: `spark-setup-qwen4.sh` / `spark-run-qwen4.sh`
serve the model, `spark-setup-monitoring.sh` watches it, and this adds the
agent layer. Hermes is CPU/RAM-only (~150–300 MB, zero GPU), so it does not
compete with vLLM.

Remote access uses the upstream-recommended path the user chose: **Tailscale
Serve** (tailnet-only HTTPS) + **Nous Portal OAuth** for the webapp sign-in
gate. The user also has a UniFi network with their own WireGuard VPN; that is
kept as an alternate mode (`direct`), not the default.

## Goals

- One script, run **on the Spark**, idempotent, matching repo conventions
  (header-block `--help`, `log`/`warn`/`die`, env overrides + CLI flags,
  platform preflight, guarded array expansion, timestamped config backups).
- Hermes installed **user-local** via the official installer
  (`curl -fsSL https://hermesagent.com/install.sh | bash -s --
  --non-interactive --skip-setup`), state left in Hermes' own `~/.hermes`.
- Model slot pointed at the local vLLM: `provider: custom`,
  `base_url: http://127.0.0.1:$VLLM_PORT/v1`, served model id cross-checked
  against the live `/v1/models`, API key read from `$SPARK_HOME/api-key`.
- Gateway runs as a **systemd user service** (`hermes gateway install`/`start`,
  linger); webapp stays on loopback `:9120`; `tailscale serve --bg 9120`
  fronts it; `hermes auth add nous` + `hermes webapp register --public-url`
  wire the OAuth sign-in gate; `hermes-mobile-app-connector` plugin verified
  for phone push.
- Final summary prints exact connection steps for phone (Mobile app →
  Connect to a Self-Hosted Server → Direct → the tailnet URL) and laptop
  (Desktop app / browser / CLI).

## Non-goals

- **No system installs.** Tailscale is *required* but the script checks and
  dies with install instructions (repo rule: the Spark track installs nothing
  system-wide). Same for the Nous account — prerequisites, stated up front.
- **No vLLM lifecycle.** `spark-run-qwen4.sh` owns the server; this script
  probes it and warns if down (setup remains valid; server can start later).
- **No messaging-platform config** (Discord/Telegram/etc.) — the ask is
  client connectivity, not chat platforms.
- **No uninstall** (`hermes uninstall` exists upstream).
- **No aux-model / reasoning-effort tuning** — Hermes defaults; fallback
  behavior verified on the Spark, not configured here.

## Constraints

- Linux on the Spark (die on macOS with an actionable message; warn, don't
  die, on non-aarch64), `set -euo pipefail`, bash-3.2-compatible expansions.
- Hermes state stays at `~/.hermes` (upstream convention — `hermes update`,
  plugins, and all docs assume it), **not** under `$SPARK_HOME`. *Author's
  call: third-party tool with strong defaults; diverging would break
  upstream ergonomics.*
- Config writes: back up `~/.hermes/config.yaml` (timestamped) before the
  first write; re-runs that change nothing produce no backup (idempotency,
  same rule as `wire-opencode-spark.sh`).
- The vLLM API key is written into Hermes config (mode `0600` preserved).
  Hermes has no `{file:...}` reference syntax like OpenCode; noted in README.
- A **Nous account** (free; no subscription needed for self-hosted) is
  required for both the OAuth sign-in gate and the Mobile app.
- Script name is `spark-setup-hermes.sh` (repo `.sh` convention) rather than
  the bare `spark-setup-hermes` in the request.

## Approaches considered

1. **Remote access** —
   - **(a) Tailscale Serve + Nous OAuth [chosen]:** the only path documented
     end-to-end for every client type, incl. Mobile pairing + push; HTTPS
     preserves browser webapp features (mic/clipboard). Cost: Tailscale on
     three devices.
   - (b) UniFi WireGuard + `hermes webapp register --lan` (plain HTTP inside
     the tunnel): user's own infra, nothing to install on the Spark, laptop
     browser/Desktop/CLI certain — but the Mobile app over plain
     `http://<ip>:9120` is undocumented, and browser secure-context features
     are lost. Kept as `--remote-access direct` alternate, not default.
   - (c) Cloudflare Tunnel: requires a domain on Cloudflare DNS; more moving
     parts. Rejected.
   - (d) LAN-only: contradicts "connect from my phone or laptop" from
     anywhere. Rejected.
2. **Install method** — (a) official installer with `--non-interactive`
   [chosen: upstream-maintained, bundles uv/Python/Node, `hermes update`
   works, plugin auto-install]; (b) `git clone` + `uv venv` (community
   pattern): more control, drifts from upstream docs. Rejected.
3. **Config writes** — (a) `hermes config set` CLI [chosen: schema-correct,
   idempotent, no YAML parsing in bash]; (b) python3 YAML edit: fallback
   only if the CLI can't cover a needed key.
4. **Gateway persistence** — (a) `hermes gateway install` + `start`
   [chosen: upstream's own systemd-user-service machinery, incl. linger];
   (b) hand-rolled systemd unit / nohup: reinvents what Hermes already owns.
   Rejected.

## Architecture (script steps)

1. **Preflight** — `uname` Linux (die on macOS), aarch64 warn; `curl`, `git`,
   `systemctl` present (die, actionable); `$SPARK_HOME/api-key` exists (die →
   "run bin/spark-setup-qwen4.sh first"); probe vLLM `127.0.0.1:$VLLM_PORT`
   with the stored key (**warn** if down, don't die); in `tailscale` mode:
   `tailscale` present + logged in (die with install instructions otherwise).
2. **Install Hermes** if `hermes` is not already on PATH: official installer,
   `--non-interactive --skip-setup --no-gateway-service` (service is installed
   later, after config, so it never starts unconfigured). Skip when present.
3. **Configure the model slot** — `hermes config set` for `model.provider`
   (`custom`), `model.default` (served id — probed from live `/v1/models`,
   else `$HERMES_MODEL` default `Qwen4-35B-A3B`), `model.base_url`,
   `model.api_key`. Backup `config.yaml` before the first write; set only
   changed keys.
4. **Nous auth** — skip if already authenticated; otherwise run
   `hermes auth add nous`, surface the sign-in URL (headless device flow —
   `auth_device_flow.py` ships with Hermes), and wait for the user to
   complete it in any browser; re-check, die with retry instructions on
   timeout.
5. **Tailscale Serve** (`tailscale` mode only) — check existing routes first
   (`tailscale serve status`; warn on a pre-existing port-443 app so we don't
   overwrite it) → `tailscale serve --bg $WEBAPP_PORT` (re-run safe) →
   capture the `https://<machine>.<tailnet>.ts.net` URL from `tailscale serve
   status`; if HTTPS certs aren't enabled yet, surface Tailscale's one-click
   approval link and stop with re-run guidance.
6. **Webapp registration** — `tailscale` mode:
   `hermes webapp register --public-url <url from step 5>`. `direct` mode:
   `hermes webapp register --lan`.
7. **Gateway service** — `hermes gateway install` (idempotent) → `start` if
   inactive, `restart --detach` if running and any config changed.
8. **Mobile connector** — verify `hermes-mobile-app-connector` is installed +
   enabled (`hermes plugins list`); install/enable if missing, then gateway
   restart.
9. **Final probe + summary** — re-probe vLLM, `hermes webapp --status`,
   `hermes gateway status`; print model id, tailnet URL, Mobile/Desktop/
   browser connection steps, push-pairing pointer, log locations
   (`~/.hermes/logs`).

### Flags and env overrides

- Flags: `--help`; `--stop` (stop the gateway service, keep state/config —
  mirrors `spark-setup-monitoring.sh --stop` semantics);
  `--remote-access tailscale|direct` (default `tailscale`; dies on unknown).
- Env: `SPARK_HOME` (`~/.spark-qwen4`), `VLLM_PORT` (`8000` — must match
  `spark-run-qwen4.sh`'s `PORT`), `HERMES_MODEL` (`Qwen4-35B-A3B`),
  `API_KEY_FILE` (`$SPARK_HOME/api-key`), `WEBAPP_PORT` (`9120`),
  `REMOTE_ACCESS` (`tailscale`), `HERMES_INSTALLER_URL`
  (`https://hermesagent.com/install.sh`).

## Error handling

- Every external dependency checked with an actionable `die` message; vLLM
  down is a `warn` (server may start later); tailscale cert not enabled →
  surface the approval link and re-run guidance; OAuth not completed → die
  with "re-run the script" (idempotent); installer failure → die pointing at
  the installer URL.

## Testing approach (macOS side, per AGENTS.md)

- `bash -n bin/spark-setup-hermes.sh`; `--help` renders (correct sed range);
  running on macOS dies at preflight (exit 1, Spark message).
- Stub-based exercise: fake `hermes`/`tailscale`/`curl` shims on a temp PATH
  to validate step order, idempotency (re-run: no config rewrite, no new
  backup), and both `--remote-access` modes — the repo's "extract the build
  lines" pattern.
- **End-to-end on the Spark** (real install, OAuth, Tailscale Serve, phone
  connection) only after asking the user — it mutates their Spark.

## Decided (author) vs. left for the builder

**Decided:** Tailscale default + `direct` alternate; official installer;
`hermes config set` strategy; `~/.hermes` home; flag/env surface above;
`.sh` filename; service installed only after config.

**Verify on the Spark during implementation** (design risks, not open
requirements): exact `hermes config set` keys and `api_key` placement;
headless `hermes auth add nous` flow; installer non-interactive behavior on
aarch64/DGX OS; vLLM streaming tool-calls with the `qwen4` parser (the config
schema documents a `model.streaming: false` escape hatch for broken
streaming-tool-call paths, e.g. upstream #72901 — test with a real tool call);
systemd lingering on DGX OS; aux-model slot fallback when only a custom
provider exists.

## Repo changes

- **New:** `bin/spark-setup-hermes.sh` (executable bit).
- **README.md:** Hermes section — purpose, usage, flags/env, client
  connection steps, prerequisites (Nous account, Tailscale).
- **AGENTS.md:** conventions only — layout list entry + one bullet (Hermes
  state lives in `~/.hermes`, a deliberate divergence from `$SPARK_HOME`) +
  verification-list addition. Per user direction, AGENTS.md is not a
  duplicate of README/code: remote-access, key-handling, and gateway
  mechanics stay in README.md and the script header.