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
  [[ "${pid}" =~ ^[0-9]+$ ]] && kill -0 "${pid}" 2>/dev/null
}

pid_command() {
  local pid="$1"
  ps -p "${pid}" -o command= 2>/dev/null || true
}

is_console_server_pid() {
  local pid="$1" cmd
  cmd="$(pid_command "${pid}")"
  [[ -n "${cmd}" ]] && [[ "${cmd}" == *"tools/console/server.py"* || "${cmd}" == *"${SERVER_PY}"* ]]
}

port_listener_pids() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -tiTCP:"${UI_PORT}" -sTCP:LISTEN 2>/dev/null | sort -u || true
  fi
}

find_console_server_pids() {
  local pids=() p
  while IFS= read -r p; do
    [[ -n "${p}" ]] || continue
    if is_console_server_pid "${p}"; then
      pids+=("${p}")
    fi
  done < <(port_listener_pids)

  if [[ "${#pids[@]}" -eq 0 ]] && command -v pgrep >/dev/null 2>&1; then
    while IFS= read -r p; do
      [[ -n "${p}" ]] || continue
      if is_console_server_pid "${p}"; then
        pids+=("${p}")
      fi
    done < <(pgrep -f "tools/console/server\\.py.*--port[[:space:]]+${UI_PORT}([[:space:]]|$)" 2>/dev/null || true)
  fi

  if [[ "${#pids[@]}" -gt 0 ]]; then
    printf '%s\n' "${pids[@]}" | sort -u
  fi
}

health_matches_pid() {
  local expected_pid="$1" body
  body="$(curl -sf --connect-timeout 1 --max-time 2 "http://127.0.0.1:${UI_PORT}/api/health" 2>/dev/null || true)"
  [[ -n "${body}" ]] || return 1
  python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
ok = data.get("ok") is True
pid = data.get("pid")
sys.exit(0 if ok and pid == int(sys.argv[2]) else 1)
' "${body}" "${expected_pid}"
}

print_log_tail() {
  if [[ -s "${LOG_FILE}" ]]; then
    echo "--- ${LOG_FILE} ---" >&2
    tail -n 30 "${LOG_FILE}" >&2
    echo "-------------------" >&2
  fi
}

start_ui() {
  mkdir -p "${STATE_DIR}"

  if [[ -f "${PID_FILE}" ]]; then
    local existing_pid
    existing_pid="$(tr -d '[:space:]' <"${PID_FILE}" 2>/dev/null || true)"
    if is_running "${existing_pid}" && is_console_server_pid "${existing_pid}" && health_matches_pid "${existing_pid}"; then
      ok "Console UI already running at http://localhost:${UI_PORT} (pid ${existing_pid})"
      return 0
    fi
    rm -f "${PID_FILE}"
  fi

  local listeners=() p
  while IFS= read -r p; do
    [[ -n "${p}" ]] && listeners+=("${p}")
  done < <(port_listener_pids)

  if [[ "${#listeners[@]}" -gt 0 ]]; then
    local desc="" has_console=false cmd
    for p in "${listeners[@]}"; do
      cmd="$(pid_command "${p}")"
      desc+="${desc:+, }pid ${p} (${cmd:-unknown})"
      if is_console_server_pid "${p}"; then
        has_console=true
      fi
    done
    if [[ "${has_console}" == true ]]; then
      die "Port ${UI_PORT} is already held by a stale Console UI process: ${desc}. Run 'make ui-stop' first."
    else
      die "Port ${UI_PORT} is already in use by another process: ${desc}. Stop it or run 'UI_PORT=<other> make ui'."
    fi
  fi

  if [[ "${UI_FOREGROUND:-0}" == "1" ]]; then
    log "Starting Console UI in foreground at http://localhost:${UI_PORT}…"
    exec python3 "${SERVER_PY}" --port "${UI_PORT}" --repo-root "${REPO_ROOT}"
  fi

  log "Starting Console UI in background at http://localhost:${UI_PORT}…"
  : >"${LOG_FILE}"
  nohup python3 "${SERVER_PY}" --port "${UI_PORT}" --repo-root "${REPO_ROOT}" \
    >"${LOG_FILE}" 2>&1 </dev/null &
  local pid=$!
  echo "${pid}" >"${PID_FILE}"

  local i
  for ((i = 1; i <= 30; i++)); do
    if ! is_running "${pid}"; then
      rm -f "${PID_FILE}"
      print_log_tail
      die "Console UI (pid ${pid}) exited unexpectedly before becoming healthy; see ${LOG_FILE}"
    fi
    if health_matches_pid "${pid}" && is_running "${pid}"; then
      ok "Console UI running at http://localhost:${UI_PORT} (and http://127.0.0.1:${UI_PORT}, pid ${pid}, log: ${LOG_FILE})"
      log "Stop with: make ui-stop"
      return 0
    fi
    sleep 0.15
  done

  if is_running "${pid}"; then
    kill "${pid}" 2>/dev/null || true
    sleep 0.2
    kill -9 "${pid}" 2>/dev/null || true
  fi
  rm -f "${PID_FILE}"
  print_log_tail
  die "Console UI (pid ${pid}) did not answer /api/health on port ${UI_PORT} in time; see ${LOG_FILE}"
}

stop_ui() {
  local targets=() p pid_from_file=""
  if [[ -f "${PID_FILE}" ]]; then
    pid_from_file="$(tr -d '[:space:]' <"${PID_FILE}" 2>/dev/null || true)"
    if is_running "${pid_from_file}" && is_console_server_pid "${pid_from_file}"; then
      targets+=("${pid_from_file}")
    fi
  fi

  while IFS= read -r p; do
    [[ -n "${p}" ]] || continue
    local already=false existing
    for existing in "${targets[@]:-}"; do
      if [[ "${existing}" == "${p}" ]]; then
        already=true
        break
      fi
    done
    if [[ "${already}" == false ]]; then
      targets+=("${p}")
    fi
  done < <(find_console_server_pids)

  if [[ "${#targets[@]}" -eq 0 ]]; then
    if [[ -f "${PID_FILE}" ]]; then
      rm -f "${PID_FILE}"
      ok "Console UI was not running (cleaned stale pid file)"
    else
      ok "Console UI is not running"
    fi
    return 0
  fi

  log "Stopping Console UI (pid: ${targets[*]})…"
  for p in "${targets[@]}"; do
    kill "${p}" 2>/dev/null || true
  done

  local i alive
  for ((i = 1; i <= 20; i++)); do
    alive=0
    for p in "${targets[@]}"; do
      if is_running "${p}"; then
        alive=1
        break
      fi
    done
    if [[ "${alive}" -eq 0 ]]; then
      rm -f "${PID_FILE}"
      ok "Console UI stopped"
      return 0
    fi
    sleep 0.15
  done

  warn "Console UI did not exit on SIGTERM; sending SIGKILL…"
  for p in "${targets[@]}"; do
    if is_running "${p}"; then
      kill -9 "${p}" 2>/dev/null || true
    fi
  done
  rm -f "${PID_FILE}"
  ok "Console UI stopped"
}

cmd="${1:-start}"
case "${cmd}" in
  start) start_ui ;;
  stop) stop_ui ;;
  *) die "Usage: $(basename "$0") <start|stop>" ;;
esac
