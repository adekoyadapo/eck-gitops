#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

CLUSTER="$(normalize_cluster "${CLUSTER:-es01}")"
export CLUSTER

RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)}"
RUN_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
mkdir -p "${RUN_DIR}"
SUMMARY_FILE="${RUN_DIR}/verify-summary.txt"

log "Starting verification gates for ${CLUSTER}..."

fail_verify() {
  echo "FAIL: $1" >> "${SUMMARY_FILE}"
  die "$1"
}

bash "${SCRIPT_DIR}/verify_health.sh" || fail_verify "Health verification failed (${CLUSTER})"
bash "${SCRIPT_DIR}/verify_versions.sh" || fail_verify "Version verification failed (${CLUSTER})"
if cluster_has_app "${CLUSTER}"; then
  bash "${SCRIPT_DIR}/verify_app.sh" || fail_verify "App verification failed"
  bash "${SCRIPT_DIR}/verify_orders_get.sh" || fail_verify "orders_get verification failed"
fi
bash "${SCRIPT_DIR}/verify_doc_counts.sh" || fail_verify "Doc count verification failed (${CLUSTER})"
if cluster_has_kibana "${CLUSTER}"; then
  bash "${SCRIPT_DIR}/verify_kibana.sh" || fail_verify "Kibana verification failed"
fi

ok "All verification gates passed for ${CLUSTER}."
