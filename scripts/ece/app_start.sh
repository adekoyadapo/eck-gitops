#!/usr/bin/env bash
# Start the local search-demo app against the active ECE deployment.
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

app_fail() {
  local msg="$1"
  if [ "${ECE_UP_SOFT:-0}" = "1" ] && [ "${ECE_APP_REQUIRED:-0}" != "1" ]; then
    warn "${msg} (inspect ${ECE_APP_LOG})"
    exit 0
  fi
  die "${msg} (inspect ${ECE_APP_LOG})"
}

case "$ECE_APP_PORT" in
  ''|*[!0-9]*)
    app_fail "Invalid ECE_APP_PORT='${ECE_APP_PORT}' (expected numeric TCP port)"
    ;;
esac
if [ "$ECE_APP_PORT" -lt 1 ] || [ "$ECE_APP_PORT" -gt 65535 ]; then
  app_fail "Invalid ECE_APP_PORT='${ECE_APP_PORT}' (must be 1..65535)"
fi
if [ "$ECE_APP_PORT" -eq 8098 ] || [ "$ECE_APP_PORT" -eq 8099 ]; then
  app_fail "ECE_APP_PORT=${ECE_APP_PORT} is reserved (8098=Flow UI, 8099=Console UI); choose another port such as 8097"
fi

mode="${MODE:-${ECE_TRAFFIC_MODE:-offpeak}}"
if [ "$mode" != "offpeak" ] && [ "$mode" != "peak" ]; then
  app_fail "Invalid traffic mode '$mode' (expected offpeak or peak)"
fi

app_url="$(ece_app_url)"

wait_for_healthz() {
  local pid="$1" timeout_s="${ECE_APP_HEALTH_TIMEOUT:-60}" start_ts now_ts hz=""
  start_ts=$(date +%s)
  while true; do
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    hz=$(curl -fsS --connect-timeout 2 --max-time 3 "${app_url}/healthz" 2>/dev/null || true)
    case "$hz" in
      *'"ok"'*) return 0 ;;
    esac
    now_ts=$(date +%s)
    if [ $((now_ts - start_ts)) -ge "$timeout_s" ]; then
      return 2
    fi
    sleep 1
  done
}

read_live_mode() {
  local resp="" parsed=""
  resp=$(curl -fsS --connect-timeout 2 --max-time 3 "${app_url}/mode" 2>/dev/null || true)
  if [ -n "$resp" ]; then
    parsed=$(printf '%s' "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("mode",""))' 2>/dev/null || true)
  fi
  if [ -n "$parsed" ]; then
    echo "$parsed"
  elif [ -f "$ECE_GEN_DIR/traffic.mode" ]; then
    tr -d '[:space:]' < "$ECE_GEN_DIR/traffic.mode"
  else
    echo "$mode"
  fi
}

# Idempotency: if app.pid points to a live search_demo process, keep it running;
# if app.pid is stale, remove and replace it.
if [ -f "$ECE_APP_PID_FILE" ]; then
  if live_pid=$(ece_app_running_pid); then
    if ! wait_for_healthz "$live_pid"; then
      kill "$live_pid" 2>/dev/null || true
      rm -f "$ECE_APP_PID_FILE"
      app_fail "Existing search-demo process (pid $live_pid) failed /healthz check at ${app_url}/healthz"
    fi
    if [ -n "${ECE_CALLER_TRAFFIC_MODE:-}" ]; then
      printf '%s\n' "$mode" > "$ECE_GEN_DIR/traffic.mode"
      curl -fsS --connect-timeout 2 --max-time 3 -X PUT \
        -H "Content-Type: application/json" \
        -d "{\"mode\":\"${mode}\"}" \
        "${app_url}/mode" >/dev/null 2>&1 || true
    fi
    active_mode="$(read_live_mode)"
    ok "search-demo already running at ${app_url} (pid ${live_pid}, mode ${active_mode})."
    exit 0
  fi
  log "Removing stale PID file ${ECE_APP_PID_FILE}."
  rm -f "$ECE_APP_PID_FILE"
fi

# Clean up any legacy traffic.py process from older runs before binding.
if [ -f "$ECE_GEN_DIR/traffic.pid" ]; then
  legacy_pid=$(tr -d '[:space:]' < "$ECE_GEN_DIR/traffic.pid" 2>/dev/null || true)
  if [ -n "$legacy_pid" ] && kill -0 "$legacy_pid" 2>/dev/null; then
    kill "$legacy_pid" 2>/dev/null || true
  fi
  rm -f "$ECE_GEN_DIR/traffic.pid"
fi

es_url=""
if [ -n "${ECE_APP_ES_URL:-}" ]; then
  es_url="$ECE_APP_ES_URL"
  if [ ! -s "$ECE_GEN_DIR/elastic_password" ]; then
    app_fail "Credentials file ${ECE_GEN_DIR}/elastic_password not found for ECE_APP_ES_URL"
  fi
  auth_code=$(python3 "${ECE_LIB_DIR}/ece_api.py" es-check-auth \
    --url "$es_url" \
    --password-file "$ECE_GEN_DIR/elastic_password" 2>/dev/null || echo "000")
  if [ "$auth_code" != "200" ]; then
    app_fail "Elasticsearch endpoint unreachable or unauthorized (HTTP ${auth_code})"
  fi
else
  if ! resolve_deployment; then
    app_fail "Deployment ${ECE_DEPLOYMENT_NAME} not found"
  fi

  info=$(curl_ece GET "/api/v1/deployments/$DEP_ID" 2>/dev/null || true)
  es_endpoint=$(printf '%s' "$info" | python3 "${ECE_LIB_DIR}/ece_api.py" extract-endpoint)
  if [ -z "$es_endpoint" ]; then
    app_fail "Could not determine Elasticsearch endpoint for ${ECE_DEPLOYMENT_NAME}"
  fi
  es_url="https://${es_endpoint}:9243"

  auth_code="000"
  if [ -s "$ECE_GEN_DIR/elastic_password" ]; then
    auth_code=$(python3 "${ECE_LIB_DIR}/ece_api.py" es-check-auth \
      --url "$es_url" \
      --password-file "$ECE_GEN_DIR/elastic_password" 2>/dev/null || echo "000")
  fi

  if [ "$auth_code" != "200" ]; then
    log "Refreshing Elasticsearch credentials for ${ECE_DEPLOYMENT_NAME}..."
    reset_resp=$(curl_ece POST "/api/v1/deployments/$DEP_ID/elasticsearch/main-elasticsearch/_reset-password" \
      -H "Content-Type: application/json" 2>/dev/null || true)
    new_pw=$(printf '%s' "$reset_resp" | python3 -c \
      'import json, sys; d = json.load(sys.stdin); print(d.get("password") or (d.get("credentials") or {}).get("password") or "")' \
      2>/dev/null || true)
    if [ -z "$new_pw" ]; then
      app_fail "Failed to obtain Elasticsearch credentials for ${ECE_DEPLOYMENT_NAME}"
    fi
    printf '%s\n' "$new_pw" > "$ECE_GEN_DIR/elastic_password"
    chmod 600 "$ECE_GEN_DIR/elastic_password"
    unset new_pw reset_resp

    for _ in 1 2 3 4 5 6; do
      auth_code=$(python3 "${ECE_LIB_DIR}/ece_api.py" es-check-auth \
        --url "$es_url" \
        --password-file "$ECE_GEN_DIR/elastic_password" 2>/dev/null || echo "000")
      if [ "$auth_code" = "200" ]; then
        break
      fi
      sleep 2
    done
    if [ "$auth_code" != "200" ]; then
      app_fail "Elasticsearch endpoint for ${ECE_DEPLOYMENT_NAME} unreachable or unauthorized (HTTP ${auth_code})"
    fi
  fi
fi

# Resolve Python interpreter: plain python3 if requirements are satisfied, else lazy cached venv.
app_python=""
if python3 -c "import elasticsearch" >/dev/null 2>&1; then
  app_python="python3"
elif [ -x "${ECE_APP_VENV}/bin/python" ] && "${ECE_APP_VENV}/bin/python" -c "import elasticsearch" >/dev/null 2>&1; then
  app_python="${ECE_APP_VENV}/bin/python"
else
  log "Creating cached virtualenv at ${ECE_APP_VENV} for app/requirements.txt..."
  mkdir -p "$ECE_GEN_DIR"
  : >> "$ECE_APP_LOG"
  chmod 600 "$ECE_APP_LOG"
  if ! python3 -m venv "$ECE_APP_VENV" >> "$ECE_APP_LOG" 2>&1; then
    app_fail "Failed to create virtualenv at ${ECE_APP_VENV}"
  fi
  if ! "${ECE_APP_VENV}/bin/pip" install --disable-pip-version-check -q -r "${REPO_ROOT}/app/requirements.txt" >> "$ECE_APP_LOG" 2>&1; then
    app_fail "Failed to install app/requirements.txt into ${ECE_APP_VENV}"
  fi
  app_python="${ECE_APP_VENV}/bin/python"
fi

mkdir -p "$ECE_GEN_DIR"
rm -f "$ECE_GEN_DIR/traffic.stats" "$ECE_GEN_DIR/traffic.stats.tmp"
printf '%s\n' "$mode" > "$ECE_GEN_DIR/traffic.mode"
: >> "$ECE_APP_LOG"
chmod 600 "$ECE_APP_LOG"

log "Starting search-demo app at ${app_url} (mode=${mode})..."
PYTHONPATH="${REPO_ROOT}/app" \
HTTP_BIND="127.0.0.1" \
HTTP_PORT="$ECE_APP_PORT" \
ES_URL="$es_url" \
ES_USER="elastic" \
ES_PASSWORD_FILE="$ECE_GEN_DIR/elastic_password" \
ES_VERIFY_CERTS="false" \
ES_INSECURE="true" \
APP_BOOTSTRAP_INDICES="true" \
TRAFFIC_CONFIG_PATH="$ECE_GEN_DIR/traffic.mode" \
TRAFFIC_RELOAD_SECONDS="1" \
TRAFFIC_PERSIST_MODE="1" \
ECE_TRAFFIC_STATS_PATH="$ECE_GEN_DIR/traffic.stats" \
nohup "$app_python" -m search_demo.main >> "$ECE_APP_LOG" 2>&1 < /dev/null &
app_pid=$!
printf '%s\n' "$app_pid" > "$ECE_APP_PID_FILE"

log "Waiting up to ${ECE_APP_HEALTH_TIMEOUT}s for ${app_url}/healthz..."
if wait_for_healthz "$app_pid"; then
  ok "search-demo running at ${app_url} (pid ${app_pid}, mode ${mode})."
  exit 0
else
  rc=$?
  if kill -0 "$app_pid" 2>/dev/null; then
    kill "$app_pid" 2>/dev/null || true
  fi
  rm -f "$ECE_APP_PID_FILE"
  if [ "$rc" -eq 1 ]; then
    app_fail "search-demo exited early before passing /healthz"
  else
    app_fail "Timed out after ${ECE_APP_HEALTH_TIMEOUT}s waiting for ${app_url}/healthz"
  fi
fi
