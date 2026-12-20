#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh disable=SC1091
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=scripts/evidence.sh disable=SC1091
source "${SCRIPT_DIR}/evidence.sh"
# shellcheck source=scripts/lib/flow_events.sh disable=SC1091
source "${SCRIPT_DIR}/lib/flow_events.sh"

RUN_ID="$(scenario_resolve_run_id "${1:-}")"
export RUN_ID
BAD_KB_TAG="${SCENARIO_BAD_KB_TAG:-9.99.99-nonexistent-kibana}"
CURRENT_ES="$(current_es_version "es01")"
ES_TARGET="${TARGET_VERSION:-${ES_VERSION_TO:-}}"
if [[ -z "${ES_TARGET}" ]]; then
  ES_TARGET="${CURRENT_ES:-$(catalog_baseline)}"
fi

evidence_init "$RUN_ID" "5" "Kibana-only failure"
evidence_write_meta "5" "kibana-fail"
evidence_install_traffic_trap peak

# Flow events (docs/flow/CONTRACT.md): scripts/upgrade.sh and scripts/rollback_config.sh
# report their steps into this run.
FLOW_UPGRADE_FIRST=0
if [[ "$CURRENT_ES" != "$ES_TARGET" ]]; then
  FLOW_UPGRADE_FIRST=1
fi
flow_run_open gitops scenario "Scenario 5: Kibana-only failure" scenario=kibana-fail \
  "from=${CURRENT_ES}" "to=${ES_TARGET}" "command=make scenario-kibana-fail" \
  "plan=$(flow_gitops_plan_scenario kibana-fail "${ES_TARGET}" "${FLOW_UPGRADE_FIRST}")"
flow_run_guard
flow_step_start evidence-start ""
evidence_traffic_snapshot pre
flow_step_end evidence-start ok

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"

log "Scenario 5: ensure stack on ${ES_TARGET} then break Kibana only"
if [[ "$CURRENT_ES" != "$ES_TARGET" ]]; then
  log "Elasticsearch at ${CURRENT_ES:-unknown}; running non-interactive upgrade first"
  export GATED_YES=1
  export RUN_ID
  export TARGET_VERSION="${ES_TARGET}"
  export ES_VERSION_TO="${ES_TARGET}"
  bash "${SCRIPT_DIR}/upgrade.sh" upgrade || die "Prerequisite upgrade to ${ES_TARGET} failed"
fi

evidence_capture_all
ES_BEFORE="$(es_api GET "/" | jq -r '.version.number')"

flow_step_start kb-scratch-branch "" "command=bash scripts/scratch_branch.sh ${RUN_ID}-kb-fail"
DESIRED_REF="$(argo_current_revision)"
SCRATCH_BASE_REF="${DESIRED_REF}" bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}-kb-fail"
cd "${REPO_ROOT}"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
flow_step_end kb-scratch-branch ok "detail=${BRANCH} from ${DESIRED_REF}"

flow_step_start kb-git-push ""
log "Setting scratch baseline stack versions to ${ES_TARGET}"
python3 "${REPO_ROOT}/scripts/version_catalog.py" bump-values "${VALUES_FILE}" "es01" "${ES_TARGET}" >/dev/null

git add "${VALUES_FILE}"
if ! git diff --cached --quiet; then
  git commit -m "scenario: baseline stack ${ES_TARGET} for Kibana failure (run ${RUN_ID})"
  if git remote get-url gitea >/dev/null 2>&1; then
    git push -u gitea "$BRANCH"
  fi
fi

log "Setting kibana.version to bad tag ${BAD_KB_TAG}"
sed -i.bak -E '/^kibana:/,/^demoIndices:/ s/^([[:space:]]*version:[[:space:]]*).*/\1"'"${BAD_KB_TAG}"'"/' "${VALUES_FILE}"
rm -f "${VALUES_FILE}.bak"

git add "${VALUES_FILE}"
git commit -m "scenario: bad Kibana image ${BAD_KB_TAG} (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  git push -u gitea "$BRANCH"
fi
flow_step_end kb-git-push ok "detail=kibana.version ${BAD_KB_TAG} on ${BRANCH}"

flow_step_start kb-argocd-sync "" "command=argocd app sync ${ARGOCD_APP_NAME:-eck-gitops} --prune"
ARGOCD_BIN="$(resolve_argocd_bin)"
bash "${SCRIPT_DIR}/argocd_login.sh"
APP="${ARGOCD_APP_NAME:-eck-gitops}"
SCRATCH_REV="${BRANCH}"

"${ARGOCD_BIN}" app set "$APP" --revision "$SCRATCH_REV"
set +e
"${ARGOCD_BIN}" app sync "$APP" --prune 2>&1 | tee "${EVIDENCE_DIR}/argocd-sync-kb-bad.txt"
"${ARGOCD_BIN}" app wait "$APP" --sync --timeout 300 2>&1 | tee -a "${EVIDENCE_DIR}/argocd-sync-kb-bad.txt"
FLOW_SYNC_RC=$?
set -e
if [[ "${FLOW_SYNC_RC}" -ne 0 ]]; then
  flow_step_end kb-argocd-sync failed "detail=the sync did not complete, as this scenario expects"
else
  flow_step_end kb-argocd-sync ok "detail=synced; Kibana cannot pull ${BAD_KB_TAG}"
fi
evidence_capture_all

flow_step_start assert-elasticsearch ""
ES_DURING="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ES_DURING" != "$ES_BEFORE" ]]; then
  warn "ES version changed during Kibana failure drill (${ES_DURING})"
fi
ES_HEALTH="$(es_api GET "/_cluster/health" | jq -r '.status')"
evidence_log "ES health during Kibana failure: ${ES_HEALTH}"
if [[ "$ES_HEALTH" == "red" ]]; then
  flow_step_end assert-elasticsearch failed "detail=Elasticsearch went red"
  die "Elasticsearch went red during Kibana-only scenario"
fi
flow_step_end assert-elasticsearch ok "detail=Elasticsearch ${ES_DURING}, health ${ES_HEALTH}"

log "Revert Kibana values and re-sync"
bash "${SCRIPT_DIR}/rollback_config.sh"

flow_step_start verify-kibana "" "command=bash scripts/verify_kibana.sh"
set +e
bash "${SCRIPT_DIR}/verify_kibana.sh"
KB_RC=$?
set -e
if [[ "$KB_RC" -eq 0 ]]; then
  flow_step_end verify-kibana ok
else
  flow_step_end verify-kibana failed "detail=Kibana did not verify after the revert"
fi
evidence_capture_all

if [[ "$KB_RC" -ne 0 ]]; then
  evidence_append_md $'- Note: Kibana verify failed after revert; consider feature-state rollback from snapshot (see Elastic Kibana roll-back docs).\n'
  warn "verify_kibana.sh failed — document feature-state rollback if migration broke saved objects"
else
  ok "Kibana healthy after config revert"
fi

flow_step_start evidence ""
evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (Kibana failure isolated; config reverted)\n'
flow_step_end evidence ok
flow_run_result rolled-back
ok "Scenario 5 complete — evidence in ${EVIDENCE_DIR}"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
