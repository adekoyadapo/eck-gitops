#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

MC_IMAGE="${MC_IMAGE:-bitnamilegacy/minio-client:2025.7.21-debian-12-r3}"
WRAP_BIN="${REPO_ROOT}/generated/bin/mc"

if command -v mc &>/dev/null; then
  ok "mc CLI already on PATH ($(mc --version 2>/dev/null | head -1 || true))"
  exit 0
fi

if command -v brew &>/dev/null; then
  log "Installing MinIO Client (mc) via Homebrew…"
  brew install minio/stable/mc
  ok "mc CLI installed ($(mc --version 2>/dev/null | head -1 || true))"
  exit 0
fi

log "Homebrew not available — creating container wrapper at generated/bin/mc"
mkdir -p "${REPO_ROOT}/generated/bin"

cat > "${WRAP_BIN}" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=scripts/common.sh
source "${REPO_ROOT}/scripts/common.sh"

MINIO_NAMESPACE="${MINIO_NAMESPACE:-minio}"
MINIO_SERVICE="${MINIO_SERVICE:-minio}"
MINIO_PF_LOCAL_PORT="${MINIO_PF_LOCAL_PORT:-9000}"
PF_PID_FILE="${REPO_ROOT}/generated/mc-minio-portforward.pid"
MC_IMAGE="${MC_IMAGE:-bitnamilegacy/minio-client:2025.7.21-debian-12-r3}"
MC_HOST_ALIAS="${MC_HOST_ALIAS:-minio}"

stop_pf() {
  if [[ -f "${PF_PID_FILE}" ]]; then
    local pid
    pid="$(cat "${PF_PID_FILE}")"
    if kill -0 "${pid}" 2>/dev/null; then
      kill "${pid}" 2>/dev/null || true
    fi
    rm -f "${PF_PID_FILE}"
  fi
}

ensure_port_forward() {
  if [[ -f "${PF_PID_FILE}" ]]; then
    local pid
    pid="$(cat "${PF_PID_FILE}")"
    if kill -0 "${pid}" 2>/dev/null; then
      return 0
    fi
  fi
  kctl -n "${MINIO_NAMESPACE}" port-forward "svc/${MINIO_SERVICE}" \
    "${MINIO_PF_LOCAL_PORT}:9000" >/dev/null 2>&1 &
  echo $! > "${PF_PID_FILE}"
  sleep 1
}

ensure_port_forward
trap stop_pf EXIT

docker run --rm -i --network host \
  -e "MC_HOST_${MC_HOST_ALIAS}=http://127.0.0.1:${MINIO_PF_LOCAL_PORT}" \
  "${MC_IMAGE}" \
  "$@"
WRAPPER

chmod +x "${WRAP_BIN}"
ok "Wrote ${WRAP_BIN} (image ${MC_IMAGE})"
warn "Add to PATH: export PATH=\"${REPO_ROOT}/generated/bin:\$PATH\""
warn "MinIO wrapper port-forwards svc/${MINIO_SERVICE:-minio} while mc runs"