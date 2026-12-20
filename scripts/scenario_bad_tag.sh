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
BAD_TAG="${SCENARIO_BAD_ES_TAG:-9.99.99-nonexistent}"
ORIG_BRANCH="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
BASELINE_VERSION="$(es_api GET "/" | jq -r '.version.number // empty')"
[[ -n "$BASELINE_VERSION" ]] || die "Could not determine current Elasticsearch version"
DESIRED_REF="$(kctl -n "${ARGOCD_NAMESPACE:-argocd}" get application \
  "${ARGOCD_APP_NAME:-eck-gitops}" -o jsonpath='{.spec.source.targetRevision}' 2>/dev/null || true)"
DESIRED_REF="${DESIRED_REF:-main}"

if ! git -C "${REPO_ROOT}" rev-parse --verify "${DESIRED_REF}^{commit}" >/dev/null 2>&1; then
  die "Argo CD targetRevision '${DESIRED_REF}' does not resolve to a local git commit; restore Argo CD to a valid revision first"
fi
if grep -Fq "${BAD_TAG}" < <(git -C "${REPO_ROOT}" show "${DESIRED_REF}:charts/eck-stack/values.yaml" 2>/dev/null); then
  die "Argo CD targetRevision '${DESIRED_REF}' already contains bad tag '${BAD_TAG}'; roll back Argo CD to a healthy revision before re-running"
fi

ARGO_REVISION_CHANGED=0
ROLLBACK_DONE=0
ARGOCD_BIN=""

_scenario_bad_tag_cleanup() {
  _evidence_trap_restore_traffic
  if [[ "${ARGO_REVISION_CHANGED}" -eq 1 && "${ROLLBACK_DONE}" -eq 0 && -n "${ARGOCD_BIN}" ]]; then
    warn "Interrupted before rollback completed; restoring Argo CD revision to ${DESIRED_REF}…"
    "${ARGOCD_BIN}" app set "${ARGOCD_APP_NAME:-eck-gitops}" --revision "${DESIRED_REF}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${ORIG_BRANCH}" && "${ORIG_BRANCH}" != "HEAD" ]]; then
    local cur
    cur="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [[ "${cur}" != "${ORIG_BRANCH}" ]]; then
      git -C "${REPO_ROOT}" checkout "${ORIG_BRANCH}" >/dev/null 2>&1 || true
    fi
  fi
}

evidence_init "$RUN_ID" "2" "Bad Elasticsearch image tag"
evidence_write_meta "2" "bad-tag"
evidence_install_traffic_trap peak
trap '_scenario_bad_tag_cleanup' EXIT

# Flow events (docs/flow/CONTRACT.md): scripts/rollback_config.sh reports its steps into this run.
flow_run_open gitops scenario "Scenario 2: bad Elasticsearch image tag" scenario=bad-tag \
  "from=${BASELINE_VERSION}" "to=${BAD_TAG}" "command=make scenario-bad-tag" \
  "plan=$(flow_gitops_plan_scenario bad-tag "${BAD_TAG}")"
flow_run_guard
flow_step_start evidence-start ""
evidence_traffic_offpeak
evidence_traffic_snapshot pre
evidence_capture_all
flow_step_end evidence-start ok

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"

log "Scenario 2: scratch branch from ${DESIRED_REF} + bad ES tag ${BAD_TAG}"
flow_step_start scratch-branch "" "command=bash scripts/scratch_branch.sh ${RUN_ID}"
SCRATCH_BASE_REF="$DESIRED_REF" bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}"
cd "${REPO_ROOT}"
flow_step_end scratch-branch ok "detail=scratch/${RUN_ID} from ${DESIRED_REF}"

flow_step_start git-push ""
log "Pinning elasticsearch.version to ${BAD_TAG} (Kibana unchanged at ${BASELINE_VERSION})"
sed -i.bak -E '/^elasticsearch:/,/^kibana:/ s/^([[:space:]]*version:[[:space:]]*).*/\1"'"${BAD_TAG}"'"/' "${VALUES_FILE}"
rm -f "${VALUES_FILE}.bak"

git add "${VALUES_FILE}"
git commit -m "scenario: bad ES image tag ${BAD_TAG} (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  git push -u gitea "scratch/${RUN_ID}"
fi
flow_step_end git-push ok "detail=elasticsearch.version ${BAD_TAG} on scratch/${RUN_ID}"

flow_step_start argocd-sync "" "command=argocd app sync ${ARGOCD_APP_NAME:-eck-gitops} --prune"
FLOW_SYNC_RC=0
ARGOCD_BIN="$(resolve_argocd_bin)"
bash "${SCRIPT_DIR}/argocd_login.sh"

log "Manual sync with bad tag (expect ImagePullBackOff / Degraded)"
ARGO_REVISION_CHANGED=1
"${ARGOCD_BIN}" app set "${ARGOCD_APP_NAME:-eck-gitops}" --revision "scratch/${RUN_ID}"
set +e
"${ARGOCD_BIN}" app sync "${ARGOCD_APP_NAME:-eck-gitops}" --prune 2>&1 | tee "${EVIDENCE_DIR}/argocd-sync-bad-tag.txt"
SYNC_RC=$?
set -e
if [[ "$SYNC_RC" -eq 0 ]]; then
  set +e
  "${ARGOCD_BIN}" app wait "${ARGOCD_APP_NAME:-eck-gitops}" --sync --health --timeout 300 2>&1 \
    | tee -a "${EVIDENCE_DIR}/argocd-sync-bad-tag.txt"
  FLOW_SYNC_RC=$?
  set -e
else
  FLOW_SYNC_RC="${SYNC_RC}"
fi
if [[ "${FLOW_SYNC_RC}" -ne 0 ]]; then
  flow_step_end argocd-sync failed "detail=the sync did not become healthy, as this scenario expects"
else
  flow_step_end argocd-sync ok "detail=the sync became healthy, which this scenario does not expect"
fi
evidence_capture_all

log "Assert Elasticsearch still on ${BASELINE_VERSION}"
flow_step_start assert-version ""
ACTUAL="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ACTUAL" != "$BASELINE_VERSION" ]]; then
  flow_step_end assert-version failed "detail=Elasticsearch reports ${ACTUAL}, expected ${BASELINE_VERSION}"
  evidence_append_md "- Assert FAIL: ES version is ${ACTUAL}, expected ${BASELINE_VERSION}\n"
  die "ES version drifted to ${ACTUAL}; expected ${BASELINE_VERSION}"
fi
ok "ES still ${BASELINE_VERSION}"
flow_step_end assert-version ok "detail=Elasticsearch still reports ${BASELINE_VERSION}"

log "Config rollback (git revert + re-sync)"
bash "${SCRIPT_DIR}/rollback_config.sh"
ROLLBACK_DONE=1

flow_step_start evidence ""
if [[ -n "${ORIG_BRANCH}" && "${ORIG_BRANCH}" != "HEAD" ]]; then
  git -C "${REPO_ROOT}" checkout "${ORIG_BRANCH}"
fi

evidence_capture_all
ES_AFTER="$(es_api GET "/" | jq -r '.version.number')"
if [[ "$ES_AFTER" != "$BASELINE_VERSION" ]]; then
  die "After rollback ES version is ${ES_AFTER}, expected ${BASELINE_VERSION}"
fi

evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (bad tag rejected; config rollback; ES on baseline version)\n'
flow_step_end evidence ok
flow_run_result rolled-back
ok "Scenario 2 complete — evidence in ${EVIDENCE_DIR}"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
