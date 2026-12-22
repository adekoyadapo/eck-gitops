#!/usr/bin/env bash
# Shared setup for the ECE path.
# shellcheck disable=SC2034

ECE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ECE_CALLER_SUFFIX="${ECE_DEPLOYMENT_SUFFIX:-}"
ECE_CALLER_START_VERSION="${ECE_START_VERSION:-}"
ECE_CALLER_TRAFFIC_MODE="${MODE:-${ECE_TRAFFIC_MODE:-}}"
ECE_CALLER_GEN_DIR="${ECE_GEN_DIR:-}"

# shellcheck source=scripts/common.sh disable=SC1091
source "${ECE_LIB_DIR}/../common.sh"
set +o pipefail

ECE_URL="${ECE_URL:-}"
ECE_USER="${ECE_USER:-}"
ECE_PASSWORD="${ECE_PASSWORD:-}"
ECE_REGION="${ECE_REGION:-ece-region}"
ECE_START_VERSION="${ECE_START_VERSION:-8.19.5}"
ECE_TARGET_VERSION="${ECE_TARGET_VERSION:-}"
ECE_PATH="${ECE_PATH:-8.19.23 9.4.9}"
ECE_EXPLICIT_SUFFIX="${ECE_CALLER_SUFFIX:-${ECE_DEPLOYMENT_SUFFIX:-}}"
ECE_DEPLOYMENT_SUFFIX="${ECE_DEPLOYMENT_SUFFIX:-demo}"
ECE_TEMPLATE_ID="${ECE_TEMPLATE_ID:-default}"

ECE_DEPLOY_APP="${ECE_DEPLOY_APP:-1}"
ECE_APP_PORT="${ECE_APP_PORT:-8097}"
ECE_TRAFFIC_MODE="${ECE_TRAFFIC_MODE:-offpeak}"
ECE_APP_REQUIRED="${ECE_APP_REQUIRED:-0}"
ECE_APP_HEALTH_TIMEOUT="${ECE_APP_HEALTH_TIMEOUT:-60}"

ECE_DEPLOYMENT_NAME="eck-flow-${ECE_DEPLOYMENT_SUFFIX}"
ECE_GEN_DIR="${ECE_CALLER_GEN_DIR:-${REPO_ROOT}/generated/ece}"
ECE_APP_PID_FILE="${ECE_GEN_DIR}/app.pid"
ECE_APP_LOG="${ECE_GEN_DIR}/app.log"
ECE_APP_VENV="${ECE_APP_VENV:-${ECE_GEN_DIR}/app-venv}"
export ECE_GEN_DIR ECE_APP_PORT ECE_TRAFFIC_MODE ECE_DEPLOY_APP ECE_APP_REQUIRED

mkdir -p "$ECE_GEN_DIR/runs"

ece_app_url() {
  echo "http://127.0.0.1:${ECE_APP_PORT}"
}

ece_app_running_pid() {
  local pid="" cmd=""
  if [ ! -f "$ECE_APP_PID_FILE" ]; then
    return 1
  fi
  pid=$(tr -d '[:space:]' < "$ECE_APP_PID_FILE" 2>/dev/null || true)
  if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
    return 1
  fi
  cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
  case "$cmd" in
    *search_demo*)
      echo "$pid"
      return 0
      ;;
  esac
  return 1
}

curl_ece() {
  local method="$1"
  local endpoint="$2"
  shift 2
  curl -sS -k -X "$method" -u "$ECE_USER:$ECE_PASSWORD" "$@" "${ECE_URL}${endpoint}"
}

resolve_deployment() {
  local listing pair found_id found_name
  listing=$(curl_ece GET "/api/v1/deployments?show_metadata=true")
  pair=$(printf '%s' "$listing" | python3 "${ECE_LIB_DIR}/ece_api.py" find-deployment \
    --name "$ECE_DEPLOYMENT_NAME" \
    --explicit "$ECE_EXPLICIT_SUFFIX")
  found_id="${pair%%|*}"
  found_name="${pair#*|}"
  if [ -n "$found_id" ] && [ "$found_name" != "$pair" ] && [ -n "$found_name" ]; then
    DEP_ID="$found_id"
    ECE_DEPLOYMENT_NAME="$found_name"
    export DEP_ID ECE_DEPLOYMENT_NAME
    return 0
  fi
  DEP_ID=""
  return 1
}

get_deployment_id() {
  if resolve_deployment; then
    echo "$DEP_ID"
  fi
}

get_zone_count() {
  if [ -n "${ECE_ZONE_COUNT:-}" ]; then
    echo "$ECE_ZONE_COUNT"
    return
  fi
  local json
  json=$(curl_ece GET "/api/v1/platform/infrastructure/allocators")
  printf '%s' "$json" | python3 "${ECE_LIB_DIR}/ece_api.py" get-zone-count
}

filter_logs() {
  # Redact credentials and API keys
  sed 's/\x1b\[[0-9;]*m//g' | grep -E -v -i 'password|passwd|secret|token|api.?key|authorization' || true
}
