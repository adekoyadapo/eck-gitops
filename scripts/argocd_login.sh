#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"

ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_LOCAL_PORT="${ARGOCD_LOCAL_PORT:-8080}"
ARGOCD_SERVER_ADDR="127.0.0.1:${ARGOCD_LOCAL_PORT}"
ARGOCD_PF_ADDRESS="127.0.0.1"
ARGOCD_BIN="${ARGOCD_BIN:-argocd}"
PF_PID_FILE="${REPO_ROOT}/generated/argocd-portforward.pid"
mkdir -p "${REPO_ROOT}/generated"

if ! command -v "${ARGOCD_BIN}" >/dev/null 2>&1; then
  if [[ -x "${REPO_ROOT}/generated/bin/argocd" ]]; then
    ARGOCD_BIN="${REPO_ROOT}/generated/bin/argocd"
  else
    die "Argo CD CLI not found. Run: make tools-argocd"
  fi
fi

if [[ "${ARGOCD_BIN}" == "${REPO_ROOT}/generated/bin/argocd" ]]; then
  ARGOCD_SERVER_ADDR="host.docker.internal:${ARGOCD_LOCAL_PORT}"
  ARGOCD_PF_ADDRESS="0.0.0.0"
fi

stop_port_forward() {
  if [[ -f "${PF_PID_FILE}" ]]; then
    local pid
    pid="$(cat "${PF_PID_FILE}")"
    if kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
    fi
    rm -f "${PF_PID_FILE}"
  fi
}

start_port_forward() {
  if [[ -f "${PF_PID_FILE}" ]]; then
    local pid
    pid="$(cat "${PF_PID_FILE}")"
    if kill -0 "${pid}" 2>/dev/null; then
      if [[ "${ARGOCD_VERIFY_PF:-0}" != "1" ]] || \
         curl -sk --connect-timeout 2 --max-time 5 "https://127.0.0.1:${ARGOCD_LOCAL_PORT}/healthz" >/dev/null 2>&1; then
        ok "Argo CD port-forward already running (pid ${pid})"
        return 0
      fi
      warn "Existing Argo CD port-forward (pid ${pid}) is unresponsive; restarting…"
      stop_port_forward
    fi
  fi

  log "Starting port-forward to argocd-server (${ARGOCD_SERVER_ADDR})…"
  kctl -n "${ARGOCD_NAMESPACE}" port-forward --address="${ARGOCD_PF_ADDRESS}" svc/argocd-server \
    "${ARGOCD_LOCAL_PORT}:443" >"${REPO_ROOT}/generated/argocd-portforward.log" 2>&1 &
  echo $! > "${PF_PID_FILE}"
  sleep 2
  ok "Port-forward started (pid $(cat "${PF_PID_FILE}"))"
}

login_argocd() {
  local password
  password="$(kctl -n "${ARGOCD_NAMESPACE}" get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' | base64 -d)"

  log "Logging in to Argo CD at ${ARGOCD_SERVER_ADDR} (admin password read from cluster secret, not written to disk)…"
  "${ARGOCD_BIN}" login "${ARGOCD_SERVER_ADDR}" \
    --username admin \
    --password "${password}" \
    --insecure \
    --grpc-web
  # Clear password from shell variable
  password=""
  ok "Argo CD CLI session configured"
}

start_port_forward
if [[ "${ARGOCD_LOGIN_LEAVE_PF:-1}" == "1" ]]; then
  trap - EXIT INT TERM
else
  trap stop_port_forward EXIT INT TERM
fi

login_argocd