#!/usr/bin/env bash
# Start, stop and drive the flow bridge (tools/flow/bridge.py).
#
#   flow.sh start          build the UI if needed, start the bridge in the background
#   flow.sh fg             same, in the foreground
#   flow.sh stop           stop the background bridge
#   flow.sh build-ui       build ui/flow if its build is missing or stale
#   flow.sh record <start|stop|status> [--title ..] [--id ..] [--no-auto]
#   flow.sh record-ece [--title ..] [--id ..] [--cmd ".."]
#
# FLOW_PORT (default 8098) selects the port; FLOW_PATH (gitops|helm|kubectl|ece)
# optionally pins the flow path. State lives in generated/flow/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${FLOW_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"

FLOW_PORT="${FLOW_PORT:-8098}"
FLOW_PATH="${FLOW_PATH:-}"
STATE_DIR="${REPO_ROOT}/generated/flow"
PID_FILE="${STATE_DIR}/bridge.pid"
LOG_FILE="${STATE_DIR}/bridge.log"
BRIDGE_PY="${SCRIPT_DIR}/bridge.py"
UI_DIR="${REPO_ROOT}/ui/flow"
URL="http://127.0.0.1:${FLOW_PORT}"

log()  { echo "[$(date +%H:%M:%S)] $*"; }
ok()   { echo "[$(date +%H:%M:%S)] ✓ $*"; }
warn() { echo "[$(date +%H:%M:%S)] ⚠ $*" >&2; }
die()  { echo "[$(date +%H:%M:%S)] ✗ $*" >&2; exit 1; }

is_running() {
  local pid="$1"
  [[ "${pid}" =~ ^[0-9]+$ ]] && kill -0 "${pid}" 2>/dev/null
}

is_bridge_pid() {
  local pid="$1" cmd
  cmd="$(ps -p "${pid}" -o command= 2>/dev/null || true)"
  [[ -n "${cmd}" && "${cmd}" == *"flow/bridge.py"* ]]
}

# Prints the pid the bridge on FLOW_PORT reports about itself, if one answers.
health_pid() {
  local body
  body="$(curl -sf --connect-timeout 1 --max-time 2 "${URL}/api/flow/health" 2>/dev/null || true)"
  [[ -n "${body}" ]] || return 1
  python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if data.get("ok") is not True or data.get("service") != "flow-bridge":
    sys.exit(1)
print(int(data.get("pid")))
' "${body}" 2>/dev/null
}

port_listener() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -tiTCP:"${FLOW_PORT}" -sTCP:LISTEN 2>/dev/null | sort -u | head -n 1 || true
  fi
}

print_log_tail() {
  if [[ -s "${LOG_FILE}" ]]; then
    echo "--- ${LOG_FILE} ---" >&2
    tail -n 30 "${LOG_FILE}" >&2
    echo "-------------------" >&2
  fi
}

# The build is stale when any source file is newer than dist/index.html.
ui_is_stale() {
  local marker="${UI_DIR}/dist/index.html" newer
  [[ -f "${marker}" ]] || return 0
  newer="$(cd "${UI_DIR}" && find . \
    \( -path ./node_modules -o -path ./dist -o -path ./.vite \
       -o -path ./test-results -o -path ./playwright-report \) -prune -o \
    -type f -newer dist/index.html -print 2>/dev/null | head -n 1)"
  [[ -n "${newer}" ]]
}

build_ui() {
  if [[ "${FLOW_SKIP_UI_BUILD:-0}" == "1" ]]; then
    return 0
  fi
  if [[ ! -f "${UI_DIR}/package.json" ]]; then
    warn "ui/flow is not in this checkout — the bridge will serve its API and a short page saying so"
    return 0
  fi
  if ! ui_is_stale; then
    return 0
  fi
  if ! command -v npm >/dev/null 2>&1; then
    warn "ui/flow needs building but npm is not installed; install Node.js, then: (cd ui/flow && npm install && npm run build)"
    return 0
  fi
  log "Building ui/flow…"
  (
    cd "${UI_DIR}"
    if [[ ! -d node_modules ]]; then
      if [[ -f package-lock.json ]]; then
        npm ci --no-audit --no-fund
      else
        npm install --no-audit --no-fund
      fi
    fi
    npm run build
  ) || {
    warn "ui/flow did not build; the bridge will still serve its API"
    return 0
  }
  ok "Built ui/flow/dist"
}

start_bridge() {
  local foreground="${1:-0}" pid listener
  mkdir -p "${STATE_DIR}"

  if pid="$(health_pid)" && is_running "${pid}"; then
    echo "${pid}" >"${PID_FILE}"
    ok "Flow bridge already running at ${URL} (pid ${pid})"
    return 0
  fi
  rm -f "${PID_FILE}"

  listener="$(port_listener)"
  if [[ -n "${listener}" ]]; then
    die "Port ${FLOW_PORT} is in use by pid ${listener} ($(ps -p "${listener}" -o command= 2>/dev/null || echo unknown)). Stop it or run 'FLOW_PORT=<other> make flow'."
  fi

  build_ui

  local -a flow_args=()
  if [[ -n "${FLOW_PATH}" ]]; then
    flow_args=(--flow "${FLOW_PATH}")
  fi

  if [[ "${foreground}" == "1" ]]; then
    log "Starting flow bridge in the foreground at ${URL} (Ctrl+C to stop)…"
    exec python3 "${BRIDGE_PY}" --port "${FLOW_PORT}" --repo-root "${REPO_ROOT}" ${flow_args[@]+"${flow_args[@]}"}
  fi

  log "Starting flow bridge in the background at ${URL}…"
  : >"${LOG_FILE}"
  nohup python3 "${BRIDGE_PY}" --port "${FLOW_PORT}" --repo-root "${REPO_ROOT}" ${flow_args[@]+"${flow_args[@]}"} \
    >"${LOG_FILE}" 2>&1 </dev/null &
  pid=$!
  echo "${pid}" >"${PID_FILE}"

  local i reported
  for ((i = 1; i <= 50; i++)); do
    if ! is_running "${pid}"; then
      rm -f "${PID_FILE}"
      print_log_tail
      die "Flow bridge (pid ${pid}) exited before becoming healthy; see ${LOG_FILE}"
    fi
    if reported="$(health_pid)" && [[ "${reported}" == "${pid}" ]]; then
      ok "Flow bridge running at ${URL} (pid ${pid}, log: ${LOG_FILE})"
      log "Open ${URL}/ — stop with: make flow-stop"
      return 0
    fi
    sleep 0.2
  done

  kill "${pid}" 2>/dev/null || true
  rm -f "${PID_FILE}"
  print_log_tail
  die "Flow bridge (pid ${pid}) did not answer ${URL}/api/flow/health in time; see ${LOG_FILE}"
}

stop_bridge() {
  local pid="" candidate
  # `make teardown` removes generated/ and the pid file with it, so the
  # bridge is also asked who it is.
  if [[ -f "${PID_FILE}" ]]; then
    candidate="$(tr -d '[:space:]' <"${PID_FILE}" 2>/dev/null || true)"
    if is_running "${candidate}" && is_bridge_pid "${candidate}"; then
      pid="${candidate}"
    fi
  fi
  if [[ -z "${pid}" ]] && candidate="$(health_pid)" && is_running "${candidate}" && is_bridge_pid "${candidate}"; then
    pid="${candidate}"
  fi

  if [[ -z "${pid}" ]]; then
    rm -f "${PID_FILE}"
    ok "Flow bridge is not running"
    return 0
  fi

  log "Stopping flow bridge (pid ${pid})…"
  kill "${pid}" 2>/dev/null || true
  local i
  for ((i = 1; i <= 40; i++)); do
    if ! is_running "${pid}"; then
      rm -f "${PID_FILE}"
      ok "Flow bridge stopped"
      return 0
    fi
    sleep 0.15
  done
  warn "Flow bridge did not exit on SIGTERM; sending SIGKILL…"
  kill -9 "${pid}" 2>/dev/null || true
  rm -f "${PID_FILE}"
  ok "Flow bridge stopped"
}

bridge_flow() {
  local body
  body="$(curl -sf --connect-timeout 1 --max-time 2 "${URL}/api/flow/state" 2>/dev/null || true)"
  [[ -n "${body}" ]] || return 1
  python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
print(data.get("flow") or "")
' "${body}" 2>/dev/null
}

record_ece() {
  local title="" replay_id="" run_cmd=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --title) title="${2:-}"; shift 2 ;;
      --id)    replay_id="${2:-}"; shift 2 ;;
      --cmd)   run_cmd="${2:-}"; shift 2 ;;
      *)       die "record-ece: unknown option: $1" ;;
    esac
  done

  export FLOW_PATH="ece"
  local pid current_flow
  if pid="$(health_pid)" && is_running "${pid}"; then
    current_flow="$(bridge_flow || true)"
    if [[ "${current_flow}" != "ece" ]]; then
      log "Restarting flow bridge on FLOW_PATH=ece (was: ${current_flow:-idle})…"
      stop_bridge
      start_bridge 0
    fi
  else
    start_bridge 0
  fi

  local -a rec_args=(--no-auto)
  if [[ -n "${title}" ]]; then
    rec_args+=(--title "${title}")
  fi
  if [[ -n "${replay_id}" ]]; then
    rec_args+=(--id "${replay_id}")
  fi

  python3 "${BRIDGE_PY}" --port "${FLOW_PORT}" record start "${rec_args[@]}"

  if [[ -z "${run_cmd}" ]]; then
    log "Run your ECE workflow, then save with: FLOW_PORT=${FLOW_PORT} make flow-record-stop"
    return 0
  fi

  local cmd_rc=0 settle="${FLOW_RECORD_SETTLE:-3}" stop_out saved_path
  log "Running command under ECE recording: ${run_cmd}"
  /bin/bash -c "${run_cmd}" || cmd_rc=$?
  sleep "${settle}"

  stop_out="$(python3 "${BRIDGE_PY}" --port "${FLOW_PORT}" record stop)"
  echo "${stop_out}"
  saved_path="$(python3 -c '
import re, sys
m = re.search(r"^Saved (\S+\.json)\b", sys.argv[1], re.M)
print(m.group(1) if m else "")
' "${stop_out}")"
  if [[ -n "${saved_path}" && -f "${saved_path}" ]]; then
    python3 "${BRIDGE_PY}" --validate "${saved_path}"
  fi
  return "${cmd_rc}"
}

cmd="${1:-start}"
shift || true
case "${cmd}" in
  start)      start_bridge 0 ;;
  fg)         start_bridge 1 ;;
  stop)       stop_bridge ;;
  build-ui)   build_ui ;;
  record)     exec python3 "${BRIDGE_PY}" --port "${FLOW_PORT}" record "$@" ;;
  record-ece) record_ece "$@" ;;
  *)          die "Usage: $(basename "$0") <start|fg|stop|build-ui|record <start|stop|status>|record-ece>" ;;
esac
