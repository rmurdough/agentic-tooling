# Spark Hermes Setup Implementation Plan

> **For agentic workers:** Use skills/coder to implement each task. Read the full task description — don't summarize or skip steps.

**Goal:** Add `bin/spark-setup-hermes.sh` — an idempotent, repo-conventional script that installs and configures Nous Research's Hermes Agent as an always-on server on the DGX Spark, serving the local Qwen4 vLLM model, reachable from phone/laptop clients via Tailscale Serve + Nous Portal OAuth.

**Architecture:** One linear bash script (same shape as `bin/spark-setup-monitoring.sh`) run on the Spark: preflight → install Hermes via the official non-interactive installer → point Hermes' model slot at the local vLLM → Nous sign-in → `tailscale serve` → webapp OAuth registration → systemd-user gateway service → mobile-connector plugin → summary with client connection steps. Docs (README.md, AGENTS.md) updated in the same change.

**Tech Stack:** Bash (macOS 3.2-compatible syntax, runs on DGX OS bash), Hermes Agent CLI (`hermes`), Tailscale CLI, curl, python3 (JSON parsing only — no jq on the Spark track).

**Spec:** `docs/specs/2026-12-30-spark-setup-hermes-design.md`

## Global Constraints

- The script runs **on the Spark**; on macOS every invocation except `--help` must die (exit 1) with a "must run on the Spark" message; non-aarch64 Linux warns, never dies.
- `#!/usr/bin/env bash` + `set -euo pipefail`; `log`/`warn`/`die` helpers copied verbatim from `bin/spark-setup-monitoring.sh:71-73` (ANSI colors unconditional).
- `--help` is rendered from the header comment via `sed -n '2,NNp' "$0" | sed 's/^# \{0,1\}//'` — compute NN from the final header; `--help` is checked **before** anything else (works on macOS).
- Argument parsing is a `while [[ $# -gt 0 ]]; case "$1" ... shift` loop (value-taking flags need `shift 2`); unknown args die with `Unknown argument: $arg (see --help)`.
- Guarded expansion `${arr[@]+"${arr[@]}"}` for any array that may be empty (bash 3.2 consistency, all scripts). No inline `{ ... }` group without `;` or newline before the closing `}`.
- Configuration via env vars with defaults + CLI flags; every env override and flag documented in the header block.
- Never mutate user config without a timestamped backup: `cp "$file" "$file.bak.$(date +%Y%m%d-%H%M%S)"` before the first write to `~/.hermes/config.yaml`; a clean re-run produces **no** writes and **no** new backups.
- Spark-track JSON parsing uses **python3** (DGX OS ships it; follow `bin/spark-run-qwen4.sh`'s `"$py" -c 'import json,sys; ...'` pattern), never jq.
- Exact env surface: `SPARK_HOME` (default `$HOME/.spark-qwen4`), `VLLM_PORT` (default `8000` — must match `spark-run-qwen4.sh`'s `PORT`), `HERMES_MODEL` (default `Qwen4-35B-A3B`), `API_KEY_FILE` (default `$SPARK_HOME/api-key`), `WEBAPP_PORT` (default `9120`), `REMOTE_ACCESS` (default `tailscale`), `HERMES_INSTALLER_URL` (default `https://hermesagent.com/install.sh`).
- Exact flag surface: `--help` / `-h`; `--stop`; `--remote-access tailscale|direct` (dies on any other value).
- **Do not run `git commit`, `git branch`, or `git push`** — AGENTS.md: changes stay in the working tree; no feature-branch workflow.
- **Do not execute anything on the Spark and do not run the real Hermes/Tailscale installers on this machine** — end-to-end verification happens only after asking the user (AGENTS.md). All testing here is macOS-side with stubs.
- The new script is committed to the working tree with the executable bit: `chmod +x bin/spark-setup-hermes.sh`.
- README.md and AGENTS.md are updated in the same change (Task 2).

## Review Focus

Input classes the spec implies that a user will hit, and the test that pins each:

1. **Re-running the script on an already-configured Spark** must be a strict no-op: no installer re-run, no `config set` calls, no new backup files, no duplicate service work. → Task 1 scenario `idempotent-rerun` (two consecutive runs; second run's stub-call log must show zero `config set`/`plugins install`/installer invocations and the backup count must stay 1).
2. **vLLM not running at setup time** must warn and continue to completion (the server can start later via `spark-run-qwen4.sh`); the model id falls back to `$HERMES_MODEL`. → Task 1 scenario `vllm-down` (exit 0, warning emitted, `model.default` set to `Qwen4-35B-A3B`).
3. **Running on macOS** must exit 1 with the Spark message before touching anything, while `--help` still exits 0. → Task 1 scenarios `macos-die` and `help`.
4. **Tailscale HTTPS certificates not yet enabled** must surface the approval guidance and exit non-zero rather than registering a broken public URL. → Task 1 scenario `certs-pending` (exit 1; output contains the re-run guidance; `hermes webapp register` was NOT called).
5. **Unknown flag or invalid `--remote-access` value** must die with a usage hint, never silently proceed. → Task 1 scenarios `unknown-arg` and `bad-mode`.

---

### Task 1: `bin/spark-setup-hermes.sh` + stub test harness

**Files:**
- Create: `bin/spark-setup-hermes.sh` (executable)
- Test: ephemeral stub harness under a `mktemp -d` scratch dir — **not committed** (this repo commits only `bin/` scripts + docs; AGENTS.md verification is exercise-based).

**Interfaces:**
- Consumes: nothing (first task). Reads `bin/spark-setup-monitoring.sh` (helper/preflight/flag conventions) and `bin/spark-run-qwen4.sh` (python3 JSON pattern, `lan_ip` detection snippet for the direct-mode summary).
- Produces: `bin/spark-setup-hermes.sh` with the flag/env surface pinned in Global Constraints; exit codes 0 (success) / 1 (die). Task 2 documents this exact surface.

**Confirmed upstream facts the script codes against** (do not re-research; all verified against `NousResearch/hermes-agent` main + `https://hermesagent.com/install.sh`):
- Installer flags: `--non-interactive` (also set by `--skip-setup`), `--no-gateway-service` (= `gateway install --decline`, so setup never starts an unconfigured service). The installer publishes the `hermes` command to `$HOME/.local/bin` and adds a PATH line to shell rc files — the current shell will NOT have it on PATH; resolve via `command -v hermes` else `$HOME/.local/bin/hermes`, and `export PATH="$HOME/.local/bin:$PATH"` after running the installer.
- Config: `hermes config get|set|show|unset|path` with dotted keys (`hermes config set display.prompt_suggestions false` is documented). Model keys: `model.provider` (`custom`; `vllm` is an alias), `model.default`, `model.base_url`, `model.api_key` (first-class; `model.key_env` and `CUSTOM_API_KEY`/`CUSTOM_BASE_URL` env also work — we use `model.api_key`).
- Auth: `hermes auth add|list|status|remove|logout`; `hermes auth add nous` = shared-credential import else **device-code login** (prints a sign-in URL; completes in any browser). `hermes auth list` for the already-signed-in check.
- Webapp: `hermes webapp register --public-url URL | --lan | --redirect-uri URI | --name NAME | --portal-url URL`; `hermes webapp --status`.
- Gateway: `hermes gateway install --if-missing`, `hermes gateway start`, `hermes gateway stop` (has `-y/--yes`; asks before interrupting live turns otherwise), `hermes gateway restart --detach`, `hermes gateway status`, `hermes gateway uninstall`.
- Plugins: `hermes plugins list|install|enable|disable|remove`.

- [x] **Step 1: Write the stub harness (red first)**

Create `hermes-test.sh` in a `mktemp -d` dir. It builds, per scenario, a fresh temp `SPARK_HOME` with an `api-key` file, a `bin/` of stubs prepended to `PATH`, and a `STUB_LOG` recording every stub invocation. **Safety pin: every scenario exports `HOME="$STUB_DIR/home"` (a temp dir) so the fake installer's `~/.local/bin/hermes` and the script's `~/.hermes` writes stay inside the sandbox — the real `$HOME` must never be touched.** Stubs:

- `uname`: prints `Linux` (scenarios that need it); scenarios `help`/`macos-die` use the real `uname` (Darwin on this machine).
- `systemctl`, `git`: no-op exit 0 (only `command -v` is used).
- `curl`: routes on arguments — (a) `-fsSL "$HERMES_INSTALLER_URL"` → print a fake installer script that writes an executable fake `hermes` stub into `$HOME/.local/bin/hermes` and exits 0; (b) probes of `http://127.0.0.1:$PORT/v1/models` → print `{"data":[{"id":"Qwen4-35B-A3B"}]}` or fail, per a `VLLM_STUB_UP` env the scenario sets.
- `tailscale`: `status` → exit 0; `serve status` → print `https://spark-test.tailnet.ts.net` (or nothing, per `TS_CERTS_STUB`); `serve --bg 9120` → print the URL, or an approval-link line with no URL when `TS_CERTS_STUB=0`.
- `hermes` (the fake one the fake installer creates): a `case`-based stub over a state file (`$STUB_DIR/hermes-state`: which subcommands have run, config values) implementing `config get/set`, `auth list/add`, `gateway status/install/start/stop/restart`, `webapp register/--status`, `plugins list/install/enable`; logs every invocation + args to `STUB_LOG`; `config get model.X` returns the value a previous `config set` wrote (so idempotency is testable); `gateway status` prints `active (running)` once started; `plugins list` prints the connector only after `plugins install`.

Scenarios (functions; each asserts exit code + stub-log contents + stdout/stderr substrings): `help`, `macos-die`, `unknown-arg`, `bad-mode`, `happy-tailscale`, `idempotent-rerun`, `vllm-down`, `certs-pending`, `happy-direct`, `stop`, `stop-without-hermes`.

Key assertions (exact substrings the script must produce):
- `macos-die`: exit 1; stderr contains `must run on the Spark`.
- `unknown-arg`: exit 1; contains `Unknown argument`.
- `bad-mode`: exit 1; contains `--remote-access`.
- `happy-tailscale`: exit 0; STUB_LOG order contains, in order: installer run → `config get` (4 keys) → `config set` (only differing keys) → `auth add nous` → `tailscale serve` → `webapp register --public-url https://spark-test.tailnet.ts.net` → `gateway install --if-missing` → `gateway start` → `plugins install hermes-mobile-app-connector` → `plugins enable` → `gateway restart --detach`; stdout contains `Qwen4-35B-A3B` and `spark-test.tailnet.ts.net`.
- `idempotent-rerun`: second run's STUB_LOG contains **zero** installer runs, **zero** `config set`, **zero** `plugins install`; exactly one `config.yaml.bak.*` file exists after both runs; exit 0.
- `vllm-down`: exit 0; stderr contains `warning`; `config get model.default` after run == `Qwen4-35B-A3B`.
- `certs-pending`: exit 1; stdout/stderr contain `re-run this script`; STUB_LOG contains **no** `webapp register`.
- `happy-direct`: exit 0; STUB_LOG contains `webapp register --lan` and **no** `tailscale` invocation; stdout contains `http://` + `:9120`.
- `stop`: exit 0; STUB_LOG's last hermes call is `gateway stop` with `-y`.
- `stop-without-hermes`: exit 1; contains `spark-setup-hermes.sh`.

Run: `bash hermes-test.sh` — Expected: every scenario FAILS (script does not exist yet).

- [x] **Step 2: Verify the harness fails**

Run: `bash "$HERMES_TEST_DIR/hermes-test.sh"`
Expected: all scenarios fail with "no such file or directory" or assertion errors — confirming the tests are real.

- [x] **Step 3: Implement the script skeleton + preflight + flag parsing**

Write `bin/spark-setup-hermes.sh`: header comment block (purpose; numbered what-it-does mirroring the spec's 9 architecture steps; Usage; Environment overrides — every env var from Global Constraints; Prerequisites: Linux/DGX OS, curl, git, systemd, an API key from `spark-setup-qwen4.sh`, Tailscale installed + signed in for the default mode, a free Nous account); `--help` check first; `log`/`warn`/`die` from the monitoring script; config vars with the exact defaults; the `while`/`case`/`shift` flag loop (`--help|-h`, `--stop`, `--remote-access` validating `tailscale|direct`, `--remote-access` without a value dies); then preflight in this order: platform die/warn → `curl`/`git`/`systemctl` presence → `VLLM_PORT`/`WEBAPP_PORT` numeric checks → API-key file check (die: `API key not found at $API_KEY_FILE. Run bin/spark-setup-qwen4.sh on the Spark first.`) → vLLM probe setting `VLLM_UP` (warn-only: `vLLM not responding on port $VLLM_PORT — continuing; start it with bin/spark-run-qwen4.sh`) → in tailscale mode, `tailscale` presence (die with the install one-liner + `sudo tailscale up`) and `tailscale status` (die: `Not signed in to Tailscale. Run: sudo tailscale up`). The `--stop` branch short-circuits after the platform preflight with only a hermes-presence check (die: `hermes not found. Run bin/spark-setup-hermes.sh (without --stop) first.`), runs `"$HERMES_BIN" gateway stop -y`, and exits 0.

Run: the harness scenarios `help`, `macos-die`, `unknown-arg`, `bad-mode`, `stop`, `stop-without-hermes`.
Expected: all six PASS.

- [x] **Step 4: Implement install + model config**

Hermes resolution: `HERMES_BIN="$(command -v hermes 2>/dev/null || true)"; [[ -x "$HERMES_BIN" ]] || HERMES_BIN="$HOME/.local/bin/hermes"`. If neither exists: `curl -fsSL "$HERMES_INSTALLER_URL" | bash -s -- --non-interactive --skip-setup --no-gateway-service` (die on failure: `Hermes installer failed (see $HERMES_INSTALLER_URL).`), then `export PATH="$HOME/.local/bin:$PATH"` and re-resolve. Model id: if `VLLM_UP`, probe `/v1/models` and take `data[0].id` via the `spark-run-qwen4.sh` python3 pattern; if the probed id differs from `$HERMES_MODEL`, log the note and use the probed id; else use `$HERMES_MODEL`. Config: read current values with `"$HERMES_BIN" config get model.<key>` for the four keys; desired values `custom` / `$MODEL_ID` / `http://127.0.0.1:$VLLM_PORT/v1` / the key file contents with whitespace stripped (`$(tr -d '[:space:]' < "$API_KEY_FILE")`). If all four match: log `Model config already up to date.` Otherwise: if `~/.hermes/config.yaml` exists, back it up once (`cp "$HERMES_CONFIG" "$HERMES_CONFIG.bak.$(date +%Y%m%d-%H%M%S)"`), then `hermes config set` each differing key and set `CONFIG_CHANGED=1`.

Check (direct two-invocation smoke test against the harness stubs — the full scenarios run after Step 5): run the script once in a tailscale-mode sandbox with the vLLM stub up; its STUB_LOG must show the installer run followed by `config get` × 4 and `config set` × 4 (fresh sandbox, nothing matches yet). Run it a second time in the same sandbox; STUB_LOG must show zero `config set` calls, and exactly one `config.yaml.bak.*` file must exist across both runs.

- [x] **Step 5: Implement auth, serve, register, gateway, plugins, summary**

- Auth: if `"$HERMES_BIN" auth list 2>/dev/null | grep -qi nous` → log `Nous auth already configured.`; else stream `"$HERMES_BIN" auth add nous` output (the device-code URL must reach the user) and on non-zero exit die: `Nous sign-in did not complete. Finish the sign-in in your browser, then re-run this script.`
- Tailscale Serve (tailscale mode only): capture `tailscale serve --bg "$WEBAPP_PORT"` output and echo it; extract `TS_URL` via `tailscale serve status | grep -oE 'https://[A-Za-z0-9.-]+\.ts\.net' | head -n1`; if empty: warn that HTTPS certificates may not be enabled (the approval link, if any, was printed above), warn `If Tailscale printed a one-click approval link, open it once, then re-run this script.`, die `Cannot proceed without the tailnet HTTPS URL.` Before serving, if `tailscale serve status` shows routes that don't include port `$WEBAPP_PORT`, warn that unrelated Serve routes exist and were left untouched.
- Register: tailscale mode → `"$HERMES_BIN" webapp register --public-url "$TS_URL"`; direct mode → `"$HERMES_BIN" webapp register --lan`.
- Gateway: `"$HERMES_BIN" gateway install --if-missing`; then `status="$("$HERMES_BIN" gateway status 2>&1 || true)"`; if it reports running/active: `(( CONFIG_CHANGED ))` → `"$HERMES_BIN" gateway restart --detach`, else log `Gateway already running; no config changes.`; if not running → `"$HERMES_BIN" gateway start`.
- Plugin: if `"$HERMES_BIN" plugins list` output mentions `hermes-mobile-app-connector` → log present; else `"$HERMES_BIN" plugins install hermes-mobile-app-connector && "$HERMES_BIN" plugins enable hermes-mobile-app-connector` and set `PLUGIN_CHANGED=1`. If `PLUGIN_CHANGED` or `CONFIG_CHANGED` and the gateway was already running → `hermes gateway restart --detach` (guard against double-restart: restart at most once per run).
- Summary (`log`/`printf` lines): `Done. Hermes Agent gateway is running on the Spark.`; `Model: $MODEL_ID (vLLM at http://127.0.0.1:$VLLM_PORT/v1)`; `hermes webapp --status` output; tailscale mode → `Connect from your phone or laptop:` with numbered steps: Tailscale signed in on this device; Hermes Mobile → Connect to a Self-Hosted Server → Direct → `$TS_URL` (no port); sign in with the Nous account; pair push under Settings → Notifications; laptop: `hermes` CLI/TUI over SSH, Hermes Desktop, or browser at `$TS_URL`. Direct mode → webapp at `http://$lan_ip:$WEBAPP_PORT` (reuse `spark-run-qwen4.sh`'s `lan_ip` detection) with a note that plain-HTTP LAN/VPN access requires the Nous OAuth sign-in and that the Mobile app is only documented over HTTPS tunnels. Always: `Logs: ~/.hermes/logs (gateway.log, agent.log)`.

Run: harness `happy-tailscale`, `happy-direct`, `certs-pending`, `idempotent-rerun`.
Expected: all PASS.

- [x] **Step 6: Run the full harness green**

Run: `bash "$HERMES_TEST_DIR/hermes-test.sh"`
Expected: all 11 scenarios PASS. If any fail, fix the **script**, not the harness assertions (the harness encodes the agreed contract).

- [x] **Step 7: Real-machine checks (macOS)**

```bash
bash -n bin/spark-setup-hermes.sh            # Expected: no output, exit 0
bin/spark-setup-hermes.sh --help             # Expected: full header rendered, exit 0
bin/spark-setup-hermes.sh                    # Expected: exit 1, "must run on the Spark"
bin/spark-setup-hermes.sh --remote-access wifi  # Expected: exit 1, usage hint
chmod +x bin/spark-setup-hermes.sh
command -v shellcheck >/dev/null && shellcheck bin/spark-setup-hermes.sh || echo "shellcheck not installed"
```
Fix any shellcheck findings; if shellcheck is absent, say so in the report.

---

### Task 2: README.md + AGENTS.md updates

**Files:**
- Modify: `README.md` (add the Hermes section in the existing style; update any script-list/TOC if present)
- Modify: `AGENTS.md` (layout list + Spark-track conventions)

**Interfaces:**
- Consumes: Task 1's verified flag/env surface and summary output (read `bin/spark-setup-hermes.sh --help` output — do not document anything the script doesn't actually do).
- Produces: documentation only; no code surface.

- [x] **Step 1: Read the current docs**

Read `README.md` and `AGENTS.md` in full; note where `spark-setup-monitoring.sh` is documented and mirror that structure.

- [x] **Step 2: Add the README section**

Add a "Hermes Agent server (Spark)" section documenting: what it does and why (agent layer on the Spark, CPU/RAM only, clients = Hermes Mobile/Desktop/browser/CLI); prerequisites (Qwen4 vLLM running via `spark-run-qwen4.sh`, Tailscale on Spark + phone + laptop, free Nous account — no subscription needed); usage (`bin/spark-setup-hermes.sh`, `--stop`, `--remote-access tailscale|direct`); the env-override table (all seven vars with defaults); what the script configures (model slot → local vLLM with the `$SPARK_HOME/api-key` key; webapp on loopback :9120 behind Tailscale Serve; Nous OAuth sign-in gate; gateway systemd user service; mobile push connector); phone and laptop connection steps; the `direct` mode caveat (plain HTTP for UniFi WireGuard/LAN use, Mobile app only documented over HTTPS); the note that Hermes state lives in `~/.hermes`, not `$SPARK_HOME`.

This section is the **single home for all user-facing Hermes detail** — AGENTS.md gets only the convention facts listed in Step 3, and the script header block stays the canonical usage/env reference. Do not restate the same detail in more than one place.

- [x] **Step 3: Update AGENTS.md — conventions only, no duplication**

**Doc-responsibility rule for this change:** AGENTS.md holds *repo conventions* — what an agent needs to work in the repo without duplicating README.md (user-facing docs) or the script header block (usage/flags/env, established in code). Do **not** describe remote access, API-key handling, gateway mechanics, or plugin behavior in AGENTS.md; those live in README.md and `bin/spark-setup-hermes.sh`'s header.

Exactly three additions:
1. **Layout block:** add `spark-setup-hermes.sh` to the Spark-track script list (agents need to know the script exists and where it lives).
2. **One Spark-track conventions bullet:** Hermes Agent state lives in `~/.hermes`, *not* `$SPARK_HOME` — a deliberate divergence because upstream tooling (`hermes update`, plugins, docs) assumes it; do not relocate it. This is a boundary fact an agent could otherwise "fix" wrongly.
3. **Verification section:** add one line to the Spark-script list — `spark-setup-hermes.sh` must die at the platform preflight when run on macOS (exit 1, "must run on the Spark" message).

Also add (author's call, one line, easy to veto): a doc-responsibility note near the top — "AGENTS.md holds repo conventions; user-facing usage, flags, and prerequisites live in README.md and script header blocks — don't duplicate them here."

- [x] **Step 4: Consistency check**

Run `bin/spark-setup-hermes.sh --help` and diff its flag/env surface against both docs — every flag and env var must appear in README, and AGENTS.md's layout list must name the script exactly as it exists on disk. Confirm no stale claims (e.g., docs mentioning a flag the script rejects).

---

## Spark verification checklist (after macOS verification — only with the user's approval)

These design risks cannot be exercised on macOS and must be confirmed on the Spark, in this order, before claiming the script works end-to-end:

1. `hermes config get model.provider` output format matches the script's comparison logic (exact string vs quoted).
2. `hermes auth list` output format and the `hermes auth add nous` headless device-code flow (URL printed, wait behavior).
3. `hermes gateway status` / `start` / `stop -y` / `restart --detach` behavior and `gateway install --if-missing` on an already-installed service; systemd linger on DGX OS.
4. Installer `--non-interactive --skip-setup --no-gateway-service` completes on aarch64/DGX OS without prompting.
5. `hermes plugins list` output format for the `hermes-mobile-app-connector` presence check.
6. A real tool-calling round-trip through vLLM (`--tool-call-parser qwen4`): if tool calls leak into plain text, set `model.streaming false` via `hermes config set` (upstream escape hatch, hermes-agent#72901) and note it in README.
7. Mobile app + Tailscale Serve + Nous OAuth connection from a real phone, and push pairing.

## Parallel Dispatch Analysis

### Batch 1 (single coder):
- Task 1 (`bin/spark-setup-hermes.sh` + harness)
  Rationale: one deliverable, one test cycle, one review surface; the harness is TDD-red-before-green within the task.

### Batch 2 (after Batch 1 — dependent, sequential):
- Task 2 (`README.md` + `AGENTS.md`)
  Rationale: docs must describe the *verified* script surface (flag names, summary output, `--help` text); no shared files with Task 1, but a content dependency, so it runs after Task 1 passes its harness. Not parallelized despite disjoint files because documenting an unverified surface risks documenting behavior that changes during Task 1.

### Not batched:
- No same-shape multi-file repetition exists; both tasks are single-subsystem.