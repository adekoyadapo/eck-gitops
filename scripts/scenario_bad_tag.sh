#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
BAD_TAG="${SCENARIO_BAD_ES_TAG:-9.6.99-nonexistent}"
ES_VERSION_FROM="${ES_VERSION_FROM:-9.5.3}"

evidence_init "$RUN_ID" "2" "Bad Elasticsearch image tag"
evidence_write_meta "2" "bad-tag"
evidence_install_traffic_trap peak
evidence_traffic_offpeak
evidence_traffic_snapshot pre
evidence_capture_all

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"

log "Scenario 2: scratch branch + bad ES tag ${BAD_TAG}"
bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}"
cd "${REPO_ROOT}"

log "Pinning elasticsearch.version to ${BAD_TAG} (Kibana unchanged at ${ES_VERSION_FROM})"
sed -i.bak -E '/^elasticsearch:/,/^kibana:/ s/^([[:space:]]*version:[[:space:]]*).*/\1"'"${BAD_TAG}"'"/' "${VALUES_FILE}"
rm -f "${VALUES_FILE}.bak"

git add "${VALUES_FILE}"
git commit -m "scenario: bad ES image tag ${BAD_TAG} (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  git push -u gitea "scratch/${RUN_ID}"
fi

ARGOCD_BIN="$(resolve_argocd_bin)"
bash "${SCRIPT_DIR}/argocd_login.sh"

log "Manual sync with bad tag (expect ImagePullBackOff / Degraded)"
"${ARGOCD_BIN}" app set "${ARGOCD_APP_NAME:-eck-gitops}" --revision "scratch/${RUN_ID}"
set +e
"${ARGOCD_BIN}" app sync "${ARGOCD_APP_NAME:-eck-gitops}" --prune 2>&1 | tee "${EVIDENCE_DIR}/argocd-sync-bad-tag.txt"
SYNC_RC=$?
set -e
if [[ "$SYNC_RC" -eq 0 ]]; then
  set +e
  "${ARGOCD_BIN}" app wait "${ARGOCD_APP_NAME:-eck-gitops}" --sync --health --timeout 300 2>&1 \
    | tee -a "${EVIDENCE_DIR}/argocd-sync-bad-tag.txt"
  set -e
fi
evidence_capture_all

log "Assert Elasticsearch still on ${ES_VERSION_FROM}"
ACTUAL="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ACTUAL" != "$ES_VERSION_FROM" ]]; then
  evidence_append_md "- Assert FAIL: ES version is ${ACTUAL}, expected ${ES_VERSION_FROM}\n"
  die "ES version drifted to ${ACTUAL}; expected ${ES_VERSION_FROM}"
fi
ok "ES still ${ES_VERSION_FROM}"

log "Config rollback (git revert + re-sync)"
bash "${SCRIPT_DIR}/rollback_config.sh"

evidence_capture_all
ES_AFTER="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ES_AFTER" != "$ES_VERSION_FROM" ]]; then
  die "After rollback ES version is ${ES_AFTER}, expected ${ES_VERSION_FROM}"
fi

evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (bad tag rejected; config rollback; ES on baseline version)\n'
ok "Scenario 2 complete — evidence in ${EVIDENCE_DIR}"