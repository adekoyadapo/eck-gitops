#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# shellcheck source=scripts/common.sh disable=SC1091
source "${REPO_ROOT}/scripts/common.sh"

UI_PORT="${UI_PORT:-8099}"
STATE_DIR="${REPO_ROOT}/generated/console"
PID_FILE="${STATE_DIR}/server.pid"
LOG_FILE="${STATE_DIR}/server.log"
SERVER_PY="${SCRIPT_DIR}/server.py"

is_running() {
  local pid="$1"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

start_ui() {
  mkdir -p "${STATE_DIR}"

  if [[ -f "${PID_FILE}" ]]; then
    local existing_pid
    existing_pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
    if is_running "${existing_pid}"; then
      ok "Console UI already running at http://localhost:${UI_PORT} (pid ${existing_pid})"
      return 0
    fi
    rm -f "${PID_FILE}"
  fi

  if [[ "${UI_FOREGROUND:-0}" == "1" ]]; then
    log "Starting Console UI in foreground at http://localhost:${UI_PORT}…"
    exec python3 "${SERVER_PY}" --port "${UI_PORT}" --repo-root "${REPO_ROOT}"
  fi

  log "Starting Console UI in background at http://localhost:${UI_PORT}…"
  nohup python3 "${SERVER_PY}" --port "${UI_PORT}" --repo-root "${REPO_ROOT}" \
    >"${LOG_FILE}" 2>&1 </dev/null &
  local pid=$!
  echo "${pid}" > "${PID_FILE}"

  local i
  for ((i = 1; i <= 20; i++)); do
    if ! is_running "${pid}"; then
      rm -f "${PID_FILE}"
      die "Console UI exited unexpectedly; check ${LOG_FILE}"
    fi
    if curl -sf "http://127.0.0.1:${UI_PORT}/api/health" >/dev/null 2>&1; then
      ok "Console UI running at http://localhost:${UI_PORT} (pid ${pid}, log: ${LOG_FILE})"
      log "Stop with: make ui-stop"
      return 0
    fi
    sleep 0.15
  done

  ok "Console UI started (pid ${pid}) at http://localhost:${UI_PORT}"
}

stop_ui() {
  if [[ ! -f "${PID_FILE}" ]]; then
    ok "Console UI is not running (no pid file at ${PID_FILE})"
    return 0
  fi

  local pid
  pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
  if ! is_running "${pid}"; then
    rm -f "${PID_FILE}"
    ok "Console UI was not running (cleaned stale pid file)"
    return 0
  fi

  log "Stopping Console UI (pid ${pid})…"
  kill "${pid}" 2>/dev/null || true
  local i
  for ((i = 1; i <= 20; i++)); do
    if ! is_running "${pid}"; then
      rm -f "${PID_FILE}"
      ok "Console UI stopped"
      return 0
    fi
    sleep 0.15
  done

  warn "Console UI did not exit on SIGTERM; sending SIGKILL…"
  kill -9 "${pid}" 2>/dev/null || true
  rm -f "${PID_FILE}"
  ok "Console UI stopped"
}

cmd="${1:-start}"
case "${cmd}" in
  start) start_ui ;;
  stop) stop_ui ;;
  *) die "Usage: $(basename "$0") <start|stop>" ;;
esac
