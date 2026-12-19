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
BASELINE_VERSION="$(es_api GET "/" | jq -r '.version.number // empty')"
[[ -n "$BASELINE_VERSION" ]] || die "Could not determine current Elasticsearch version"
DESIRED_REF="$(kctl -n "${ARGOCD_NAMESPACE:-argocd}" get application \
  "${ARGOCD_APP_NAME:-eck-gitops}" -o jsonpath='{.spec.source.targetRevision}' 2>/dev/null || true)"
DESIRED_REF="${DESIRED_REF:-main}"

evidence_init "$RUN_ID" "2" "Bad Elasticsearch image tag"
evidence_write_meta "2" "bad-tag"
evidence_install_traffic_trap peak
evidence_traffic_offpeak
evidence_traffic_snapshot pre
evidence_capture_all

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"

log "Scenario 2: scratch branch from ${DESIRED_REF} + bad ES tag ${BAD_TAG}"
SCRATCH_BASE_REF="$DESIRED_REF" bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}"
cd "${REPO_ROOT}"

log "Pinning elasticsearch.version to ${BAD_TAG} (Kibana unchanged at ${BASELINE_VERSION})"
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

log "Assert Elasticsearch still on ${BASELINE_VERSION}"
ACTUAL="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ACTUAL" != "$BASELINE_VERSION" ]]; then
  evidence_append_md "- Assert FAIL: ES version is ${ACTUAL}, expected ${BASELINE_VERSION}\n"
  die "ES version drifted to ${ACTUAL}; expected ${BASELINE_VERSION}"
fi
ok "ES still ${BASELINE_VERSION}"

log "Config rollback (git revert + re-sync)"
bash "${SCRIPT_DIR}/rollback_config.sh"

evidence_capture_all
ES_AFTER="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ES_AFTER" != "$BASELINE_VERSION" ]]; then
  die "After rollback ES version is ${ES_AFTER}, expected ${BASELINE_VERSION}"
fi

evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (bad tag rejected; config rollback; ES on baseline version)\n'
ok "Scenario 2 complete — evidence in ${EVIDENCE_DIR}"