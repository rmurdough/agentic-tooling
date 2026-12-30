#!/usr/bin/env bash
#
# spark-setup-monitoring.sh — Stand up Prometheus + Grafana on an NVIDIA DGX
# Spark so Qwen4 vLLM token stats (throughput, TTFT, KV cache pressure,
# queue depth) can be watched from a web UI.
#
# What it does:
#   1. Creates $SPARK_HOME/monitor/ and writes prometheus.yml, which
#      scrapes the vLLM /metrics endpoint (port 8000). Stock vLLM only
#      requires the API key on /v1/* paths — /metrics is open — so no
#      secret is stored here; the script probes /metrics at the end and
#      warns if a build ever differs.
#   2. Downloads the official vLLM Grafana dashboards (performance + query
#      statistics) into monitor/dashboards/ (skipped if already present;
#      DASHBOARD_BASE_URL overrides the source).
#   3. Writes Grafana file provisioning (Prometheus datasource + dashboard
#      provider), so the UI works out of the box.
#   4. Pulls the images if missing, then (re)creates two containers on the
#      host network:
#        - qwen4-prometheus  (prom/prometheus; metrics kept in the
#                             qwen4-prometheus-data volume)
#        - qwen4-grafana     (grafana/grafana; admin password generated
#                             once into monitor/grafana-admin-password,
#                             mode 0600)
#   5. Waits for both APIs, probes /metrics, and prints the Grafana URL +
#      login.
#
# Idempotent: safe to re-run. Healthy containers are reused; a container is
# recreated when its generated config changed (e.g. after a port or
# scrape-interval change). --stop keeps the data volumes.
#
# Usage:
#   bin/spark-setup-monitoring.sh         set up (or refresh) monitoring
#   bin/spark-setup-monitoring.sh --stop  stop and remove both containers
#   bin/spark-setup-monitoring.sh --logs  follow the Grafana log
#   bin/spark-setup-monitoring.sh --print-cmd  print the docker run commands
#   bin/spark-setup-monitoring.sh --help  show this help
#
# Environment overrides:
#   SPARK_HOME            state directory (default: ~/.spark-qwen4)
#   VLLM_PORT              Qwen4 vLLM API port to scrape (default: 8000 —
#                          must match bin/spark-run-qwen4.sh's PORT)
#   PROM_PORT              Prometheus port (default: 9090)
#   GRAFANA_PORT           Grafana port (default: 3000)
#   PROM_IMAGE             Prometheus image (default: prom/prometheus:latest)
#   GRAFANA_IMAGE          Grafana image (default: grafana/grafana:latest)
#   PROM_CONTAINER         Prometheus container name (default: qwen4-prometheus)
#   GRAFANA_CONTAINER       Grafana container name (default: qwen4-grafana)
#   SCRAPE_INTERVAL        Prometheus scrape interval (default: 5s)
#   PROM_RETENTION         how long metrics are kept (default: 15d)
#   GRAFANA_ADMIN_USER      Grafana admin user (default: admin)
#   GRAFANA_ADMIN_PASSWORD  Grafana admin password (default: generated once
#                          into $SPARK_HOME/monitor/grafana-admin-password;
#                          applies at first start only — change it in the UI
#                          afterwards, or wipe the grafana data volume)
#   DASHBOARD_BASE_URL     where the official dashboard JSONs are fetched
#                          from (default: the vLLM repo's
#                          examples/observability/dashboards/grafana on main)
#
# Prerequisite: Docker (DGX OS ships it). The Qwen4 server itself is
# optional — without it the Prometheus target just shows as down until
# bin/spark-run-qwen4.sh is serving.

set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  sed -n '2,62p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- Configuration -----------------------------------------------------------

SPARK_HOME="${SPARK_HOME:-$HOME/.spark-qwen4}"
VLLM_PORT="${VLLM_PORT:-8000}"
PROM_PORT="${PROM_PORT:-9090}"
GRAFANA_PORT="${GRAFANA_PORT:-3000}"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:latest}"
GRAFANA_IMAGE="${GRAFANA_IMAGE:-grafana/grafana:latest}"
PROM_CONTAINER="${PROM_CONTAINER:-qwen4-prometheus}"
GRAFANA_CONTAINER="${GRAFANA_CONTAINER:-qwen4-grafana}"
SCRAPE_INTERVAL="${SCRAPE_INTERVAL:-5s}"
PROM_RETENTION="${PROM_RETENTION:-15d}"
GRAFANA_ADMIN_USER="${GRAFANA_ADMIN_USER:-admin}"
GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-}"
DASHBOARD_BASE_URL="${DASHBOARD_BASE_URL:-https://raw.githubusercontent.com/vllm-project/vllm/main/examples/observability/dashboards/grafana}"

MONITOR_DIR="$SPARK_HOME/monitor"
PROM_CONF="$MONITOR_DIR/prometheus.yml"
PROM_DATA_VOLUME="qwen4-prometheus-data"
GRAFANA_DATA_VOLUME="qwen4-grafana-data"
DASHBOARD_FILES=(performance_statistics.json query_statistics.json)

DO_STOP=0
DO_LOGS=0
DO_PRINT_CMD=0

for arg in "$@"; do
  case "$arg" in
    --stop)       DO_STOP=1 ;;
    --logs)       DO_LOGS=1 ;;
    --print-cmd)  DO_PRINT_CMD=1 ;;
    *) die "Unknown argument: $arg (see --help)" ;;
  esac
done

# --- Preflight ------------------------------------------------------------------

[[ "$(uname -s)" == "Linux" ]] || die "spark-setup-monitoring.sh monitors the Qwen4 vLLM server from the Spark itself and must run on the Spark (Linux / DGX OS), not on macOS."
[[ "$(uname -m)" == "aarch64" ]] || warn "Not running on aarch64 — this toolchain is tested on DGX Spark (GB10). Continuing, but behavior on other hardware is not guaranteed."
command -v docker >/dev/null 2>&1 || die "Docker not found. DGX OS ships Docker preinstalled; on other hosts install Docker first."
docker info >/dev/null 2>&1 || die "Docker daemon not reachable. Start it (sudo systemctl start docker), or add your user to the docker group and log in again: sudo usermod -aG docker \$USER"
command -v curl >/dev/null 2>&1 || die "curl not found."

[[ "$VLLM_PORT" =~ ^[0-9]+$ ]] || die "VLLM_PORT must be a number (got '$VLLM_PORT')."
[[ "$PROM_PORT" =~ ^[0-9]+$ ]] || die "PROM_PORT must be a number (got '$PROM_PORT')."
[[ "$GRAFANA_PORT" =~ ^[0-9]+$ ]] || die "GRAFANA_PORT must be a number (got '$GRAFANA_PORT')."
[[ "$SCRAPE_INTERVAL" =~ ^[0-9]+(ms|s|m|h)$ ]] || die "SCRAPE_INTERVAL must be a duration like 5s or 500ms (got '$SCRAPE_INTERVAL')."
[[ "$PROM_RETENTION" =~ ^[0-9]+(ms|s|m|h|d|y)$ ]] || die "PROM_RETENTION must be a duration like 15d (got '$PROM_RETENTION')."

# --- --stop / --logs ---------------------------------------------------------------

if (( DO_STOP )); then
  found=0
  for c in "$PROM_CONTAINER" "$GRAFANA_CONTAINER"; do
    if docker inspect "$c" >/dev/null 2>&1; then
      docker rm -f "$c" >/dev/null
      log "Stopped and removed container '$c'."
      found=1
    fi
  done
  (( found )) || die "No monitoring containers found ('$PROM_CONTAINER' / '$GRAFANA_CONTAINER')."
  log "Metrics history kept in the $PROM_DATA_VOLUME / $GRAFANA_DATA_VOLUME volumes."
  log "To wipe it too: docker volume rm $PROM_DATA_VOLUME $GRAFANA_DATA_VOLUME"
  exit 0
fi

if (( DO_LOGS )); then
  exec docker logs -f "$GRAFANA_CONTAINER"
fi

# --- Generated config ---------------------------------------------------------------
# install_config DEST CONTENT — writes CONTENT (+ trailing newline, mode 0644;
# these files hold no secrets, and the containers' non-root users must be able
# to read them). Returns 0 when the content changed or DEST was created,
# 1 when it was already identical.
install_config() {
  local dest="$1" content="$2" tmp
  tmp="$(mktemp "${dest}.tmp.XXXXXX")"
  printf '%s\n' "$content" > "$tmp"
  chmod 644 "$tmp"
  if [[ -f "$dest" ]] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$dest"
  return 0
}

log "Preparing $MONITOR_DIR ..."
mkdir -p "$MONITOR_DIR/grafana/provisioning/datasources" \
         "$MONITOR_DIR/grafana/provisioning/dashboards" \
         "$MONITOR_DIR/dashboards"

prom_conf_changed=0
grafana_conf_changed=0

prom_conf_content="$(printf '%s\n' \
  'global:' \
  "  scrape_interval: $SCRAPE_INTERVAL" \
  'scrape_configs:' \
  '  - job_name: vllm' \
  '    metrics_path: /metrics' \
  '    static_configs:' \
  "      - targets: ['127.0.0.1:$VLLM_PORT']")"

if install_config "$PROM_CONF" "$prom_conf_content"; then
  prom_conf_changed=1
  log "Wrote $PROM_CONF"
else
  log "$PROM_CONF unchanged."
fi

datasource_content="$(printf '%s\n' \
  'apiVersion: 1' \
  'datasources:' \
  '  - name: Prometheus' \
  '    uid: prometheus' \
  '    type: prometheus' \
  '    access: proxy' \
  "    url: http://127.0.0.1:$PROM_PORT" \
  '    isDefault: true')"

provider_content="$(printf '%s\n' \
  'apiVersion: 1' \
  'providers:' \
  '  - name: vllm' \
  '    folder: vLLM' \
  '    type: file' \
  '    disableDeletion: true' \
  '    updateIntervalSeconds: 30' \
  '    options:' \
  '      path: /opt/vllm-dashboards')"

if install_config "$MONITOR_DIR/grafana/provisioning/datasources/prometheus.yaml" "$datasource_content"; then
  grafana_conf_changed=1
fi
if install_config "$MONITOR_DIR/grafana/provisioning/dashboards/vllm.yaml" "$provider_content"; then
  grafana_conf_changed=1
fi

# --- Dashboards ----------------------------------------------------------------------

py="$SPARK_HOME/venv/bin/python"
[[ -x "$py" ]] || py="$(command -v python3 || true)"

for f in "${DASHBOARD_FILES[@]}"; do
  dest="$MONITOR_DIR/dashboards/$f"
  if [[ -s "$dest" ]]; then
    log "Dashboard $f already present — skipping download."
    continue
  fi
  log "Downloading dashboard $f ..."
  if curl -fsSL --max-time 60 -o "$dest.part" "$DASHBOARD_BASE_URL/$f"; then
    if [[ -z "$py" ]] || "$py" -c 'import json,sys; json.load(open(sys.argv[1]))' "$dest.part" 2>/dev/null; then
      mv "$dest.part" "$dest"
      chmod 644 "$dest"
      log "Saved -> $dest"
    else
      rm -f "$dest.part"
      warn "$DASHBOARD_BASE_URL/$f did not return valid JSON — skipped (Grafana still works; import the JSON manually)."
    fi
  else
    rm -f "$dest.part"
    warn "Could not download $f from $DASHBOARD_BASE_URL — skipped (Grafana still works; import the JSON manually)."
  fi
done

# --- Grafana admin password -----------------------------------------------------------

admin_pw_file="$MONITOR_DIR/grafana-admin-password"
if [[ -n "$GRAFANA_ADMIN_PASSWORD" ]]; then
  admin_pw="$GRAFANA_ADMIN_PASSWORD"
  pw_origin="GRAFANA_ADMIN_PASSWORD (env)"
elif [[ -s "$admin_pw_file" ]]; then
  admin_pw="$(tr -d '[:space:]' < "$admin_pw_file")"
  pw_origin="$admin_pw_file"
else
  if command -v openssl >/dev/null 2>&1; then
    admin_pw="$(openssl rand -hex 12)"
  else
    admin_pw="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  fi
  ( umask 077; printf '%s' "$admin_pw" > "$admin_pw_file" )
  pw_origin="$admin_pw_file (generated)"
  log "Generated a Grafana admin password -> $admin_pw_file (mode 0600)."
fi

# --- Container commands ----------------------------------------------------------------

prom_cmd=(docker run -d --name "$PROM_CONTAINER"
  --network host
  --restart unless-stopped
  -v "$PROM_CONF:/etc/prometheus/prometheus.yml:ro"
  -v "$PROM_DATA_VOLUME:/prometheus"
  "$PROM_IMAGE"
  "--config.file=/etc/prometheus/prometheus.yml"
  "--storage.tsdb.path=/prometheus"
  "--storage.tsdb.retention.time=$PROM_RETENTION")

grafana_cmd=(docker run -d --name "$GRAFANA_CONTAINER"
  --network host
  --restart unless-stopped
  -e "GF_SECURITY_ADMIN_USER=$GRAFANA_ADMIN_USER"
  -e "GF_SECURITY_ADMIN_PASSWORD=$admin_pw"
  -e "GF_SERVER_HTTP_PORT=$GRAFANA_PORT"
  -e "GF_USERS_ALLOW_SIGN_UP=false"
  -e "GF_ANALYTICS_REPORTING_ENABLED=false"
  -v "$MONITOR_DIR/grafana/provisioning:/etc/grafana/provisioning:ro"
  -v "$MONITOR_DIR/dashboards:/opt/vllm-dashboards:ro"
  -v "$GRAFANA_DATA_VOLUME:/var/lib/grafana"
  "$GRAFANA_IMAGE")

if (( DO_PRINT_CMD )); then
  printf '%q ' "${prom_cmd[@]}"; echo; echo
  printf '%q ' "${grafana_cmd[@]}"; echo
  exit 0
fi

# --- Start (or reuse) -------------------------------------------------------------------

pull_image() {
  if docker image inspect "$1" >/dev/null 2>&1; then
    log "Container image $1 already present — skipping pull."
  else
    log "Pulling $1 (one-time) ..."
    docker pull "$1" || die "docker pull $1 failed. Check network / registry access and re-run."
  fi
}
pull_image "$PROM_IMAGE"
pull_image "$GRAFANA_IMAGE"

http_status() {
  # Prints the HTTP status of a URL ("000" when nothing is listening).
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" 2>/dev/null || true
}

wait_healthy() {
  # $1 = label, $2 = health URL, $3 = container name. 120s is plenty: both
  # services start in seconds once their images are pulled.
  log "Waiting for $1 ..."
  local elapsed=0 restarts
  while :; do
    if [[ "$(http_status "$2")" == "200" ]]; then
      log "$1 is up."
      return 0
    fi
    restarts="$(docker inspect -f '{{.RestartCount}}' "$3" 2>/dev/null || echo 0)"
    if [[ "$restarts" != "0" ]]; then
      warn "$1 failed to start (restart count $restarts). Last 25 log lines:"
      docker logs --tail 25 "$3" >&2 || true
      die "It did not become healthy. Check: docker logs $3"
    fi
    sleep 2; elapsed=$(( elapsed + 2 ))
    (( elapsed >= 120 )) && { warn "$1 did not come up within 120s."; docker logs --tail 25 "$3" >&2 || true; die "Check: docker logs $3"; }
  done
}

if [[ "$(http_status "http://127.0.0.1:$PROM_PORT/-/healthy")" == "200" ]]; then
  if (( prom_conf_changed )); then
    warn "prometheus.yml changed — recreating '$PROM_CONTAINER' to pick it up."
    docker rm -f "$PROM_CONTAINER" >/dev/null
    "${prom_cmd[@]}" >/dev/null
  else
    log "Prometheus already running on port $PROM_PORT — reusing it."
  fi
elif docker inspect "$PROM_CONTAINER" >/dev/null 2>&1; then
  warn "Container '$PROM_CONTAINER' exists but the API is not answering — recreating it."
  docker rm -f "$PROM_CONTAINER" >/dev/null
  "${prom_cmd[@]}" >/dev/null
else
  log "Starting Prometheus on port $PROM_PORT ..."
  "${prom_cmd[@]}" >/dev/null
fi
wait_healthy "Prometheus" "http://127.0.0.1:$PROM_PORT/-/healthy" "$PROM_CONTAINER"

if [[ "$(http_status "http://127.0.0.1:$GRAFANA_PORT/api/health")" == "200" ]]; then
  if (( grafana_conf_changed )); then
    warn "Grafana provisioning changed — recreating '$GRAFANA_CONTAINER' to pick it up."
    docker rm -f "$GRAFANA_CONTAINER" >/dev/null
    "${grafana_cmd[@]}" >/dev/null
  else
    log "Grafana already running on port $GRAFANA_PORT — reusing it."
  fi
elif docker inspect "$GRAFANA_CONTAINER" >/dev/null 2>&1; then
  warn "Container '$GRAFANA_CONTAINER' exists but the API is not answering — recreating it."
  docker rm -f "$GRAFANA_CONTAINER" >/dev/null
  "${grafana_cmd[@]}" >/dev/null
else
  log "Starting Grafana on port $GRAFANA_PORT (first start initializes the database) ..."
  "${grafana_cmd[@]}" >/dev/null
fi
wait_healthy "Grafana" "http://127.0.0.1:$GRAFANA_PORT/api/health" "$GRAFANA_CONTAINER"

# --- Verify the scrape target -----------------------------------------------------------

metrics_status="$(http_status "http://127.0.0.1:$VLLM_PORT/metrics")"
case "$metrics_status" in
  200)
    log "vLLM /metrics is reachable — Prometheus will scrape it."
    ;;
  401|403)
    warn "This vLLM build answers /metrics with $metrics_status — stock vLLM leaves it open (only /v1/* is key-protected)."
    warn "If your build requires the key, add an 'authorization' Bearer block to $PROM_CONF (see README → DGX Spark notes → Monitoring) and re-run."
    ;;
  *)
    if [[ "$(http_status "http://127.0.0.1:$VLLM_PORT/v1/models")" == "200" ]]; then
      warn "GET /metrics returned $metrics_status on a server that answers /v1 — check VLLM_PORT (must match bin/spark-run-qwen4.sh's PORT)."
    else
      log "vLLM is not running on 127.0.0.1:$VLLM_PORT — fine; Prometheus will retry once bin/spark-run-qwen4.sh is serving."
    fi
    ;;
esac

# --- Summary -----------------------------------------------------------------------------

lan_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$lan_ip" ]] || lan_ip="<spark-ip>"

cat <<EOF

Done. Prometheus + Grafana are running on the Spark.

  Grafana UI:    http://$lan_ip:$GRAFANA_PORT   (user: $GRAFANA_ADMIN_USER)
  Grafana pw:   $pw_origin
  Prometheus:   http://$lan_ip:$PROM_PORT        (raw metrics; no auth)
  vLLM metrics: http://$lan_ip:$VLLM_PORT/metrics
  Config:       $PROM_CONF  (scrape_interval $SCRAPE_INTERVAL, retention $PROM_RETENTION)

  The official vLLM dashboards are pre-provisioned under the "vLLM" folder
  (Prometheus datasource included — nothing to configure).

Manage:
  Stop:         bin/spark-setup-monitoring.sh --stop   (data volumes are kept)
  Logs:         bin/spark-setup-monitoring.sh --logs   (or: docker logs -f $GRAFANA_CONTAINER)
  Wipe history: docker volume rm $PROM_DATA_VOLUME $GRAFANA_DATA_VOLUME
  Images/env:   change with --stop, then re-run (e.g. PROM_RETENTION=90d).

EOF
