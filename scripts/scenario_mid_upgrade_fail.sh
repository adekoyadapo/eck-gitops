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
CURRENT_VER="$(current_es_version "es01")"
[[ -n "$CURRENT_VER" ]] || CURRENT_VER="$(catalog_baseline)"
export ES_VERSION_FROM="${ES_VERSION_FROM:-${CURRENT_VER}}"
TARGET_VER="${TARGET_VERSION:-${ES_VERSION_TO:-}}"
if [[ -z "${TARGET_VER}" ]]; then
  TARGET_VER="$(catalog_default_target "${CURRENT_VER}" upgrade)" || die "No valid upgrade target from ${CURRENT_VER}"
fi
export TARGET_VERSION="${TARGET_VER}"
export ES_VERSION_TO="${TARGET_VER}"
FALLBACK_RESTORE="${SCENARIO3_FALLBACK_RESTORE:-1}"

evidence_init "$RUN_ID" "3" "Mid-upgrade verification failure"
evidence_write_meta "3" "mid-upgrade-fail"
evidence_install_traffic_trap peak

# Flow events (docs/flow/CONTRACT.md).
flow_run_open gitops scenario "Scenario 3: upgrade stalls mid-roll" scenario=mid-upgrade-fail \
  "from=${ES_VERSION_FROM}" "to=${ES_VERSION_TO}" "command=make scenario-mid-upgrade-fail" \
  "plan=$(flow_gitops_plan_scenario mid-upgrade-fail "${ES_VERSION_TO}")"
flow_run_guard
flow_step_start evidence-start ""
evidence_traffic_offpeak
evidence_traffic_snapshot pre
flow_step_end evidence-start ok

VALUES_FILE="${REPO_ROOT}/charts/eck-stack/values.yaml"

log "Scenario 3: upgrade with CPU throttle values toggle (mid-roll chaos)"
flow_step_start preflight "" "command=bash scripts/upgrade_preflight.sh"
bash "${SCRIPT_DIR}/upgrade_preflight.sh"
flow_step_end preflight ok
flow_step_start snapshot "" "command=bash scripts/upgrade_snapshot.sh"
bash "${SCRIPT_DIR}/upgrade_snapshot.sh"
flow_step_end snapshot ok
flow_step_start scratch-branch "" "command=bash scripts/scratch_branch.sh ${RUN_ID}"
DESIRED_REF="$(argo_current_revision)"
SCRATCH_BASE_REF="${DESIRED_REF}" bash "${SCRIPT_DIR}/scratch_branch.sh" "${RUN_ID}"
cd "${REPO_ROOT}"
flow_step_end scratch-branch ok "detail=scratch/${RUN_ID} from ${DESIRED_REF}"

flow_step_start git-push ""
log "Bump to ${ES_VERSION_TO} and throttle elasticsearch CPU limits in one commit"
python3 "${REPO_ROOT}/scripts/version_catalog.py" bump-values "${VALUES_FILE}" "es01" "${ES_VERSION_TO}" >/dev/null
sed -i.bak -E '/^elasticsearch:/,/^kibana:/ s/^([[:space:]]*cpu:[[:space:]]*).*/\110m/' "${VALUES_FILE}"
rm -f "${VALUES_FILE}.bak"

git add "${VALUES_FILE}"
git commit -m "scenario: upgrade ${ES_VERSION_FROM} -> ${ES_VERSION_TO} with CPU throttle (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  git push -u gitea "scratch/${RUN_ID}"
fi
flow_step_end git-push ok "detail=${ES_VERSION_FROM} -> ${ES_VERSION_TO} with a CPU throttle on scratch/${RUN_ID}"

flow_step_start argocd-sync "" "command=argocd app sync ${ARGOCD_APP_NAME:-eck-gitops} --prune"
ARGOCD_BIN="$(resolve_argocd_bin)"
bash "${SCRIPT_DIR}/argocd_login.sh"
APP="${ARGOCD_APP_NAME:-eck-gitops}"
REV="scratch/${RUN_ID}"

"${ARGOCD_BIN}" app set "$APP" --revision "$REV"
log "Sync with throttle (expect PostSync / health timeout)"
set +e
"${ARGOCD_BIN}" app sync "$APP" --prune 2>&1 | tee "${EVIDENCE_DIR}/argocd-sync-throttle.txt"
"${ARGOCD_BIN}" app wait "$APP" --sync --health --timeout 600 2>&1 | tee -a "${EVIDENCE_DIR}/argocd-sync-throttle.txt"
WAIT_RC=$?
set -e
evidence_capture_all

if [[ "$WAIT_RC" -ne 0 ]]; then
  log "Sync/verify failed as expected (rc=${WAIT_RC}); terminating operation and removing throttle config"
  flow_step_end argocd-sync failed "detail=the sync did not become healthy, as this scenario expects"
  flow_step_start terminate-sync "" "command=argocd app terminate-op ${APP}"
  set +e
  "${ARGOCD_BIN}" app terminate-op "$APP" 2>&1 | tee "${EVIDENCE_DIR}/argocd-terminate.txt"
  set -e
  flow_step_end terminate-sync ok
else
  warn "Sync reached healthy unexpectedly; still removing throttle config for drill"
  flow_step_end argocd-sync ok "detail=the sync became healthy, which this scenario does not expect"
  flow_step_end terminate-sync skipped "detail=there was no stuck sync to terminate"
fi

flow_step_start git-recover ""
log "Committing recovery values: keep ${ES_VERSION_TO}, restore normal Elasticsearch CPU"
python3 - "${VALUES_FILE}" "charts/eck-stack/values.yaml" <<'PY'
import subprocess
import sys
from pathlib import Path

path = Path(sys.argv[1])
repo_path = sys.argv[2]
lines = path.read_text(encoding="utf-8").splitlines()
baseline = subprocess.check_output(
    ["git", "show", f"HEAD^:{repo_path}"],
    text=True,
).splitlines()


def elasticsearch_cpu_lines(values: list[str]) -> list[str]:
    result = []
    in_es = False
    for line in values:
        if line.startswith("elasticsearch:"):
            in_es = True
        elif line.startswith("kibana:"):
            in_es = False
        if in_es and line.lstrip().startswith("cpu:"):
            result.append(line)
    return result


baseline_cpu = iter(elasticsearch_cpu_lines(baseline))
out = []
in_es = False
for line in lines:
    if line.startswith("elasticsearch:"):
        in_es = True
    elif line.startswith("kibana:"):
        in_es = False
    if in_es and line.lstrip().startswith("cpu:"):
        try:
            line = next(baseline_cpu)
        except StopIteration as exc:
            raise SystemExit("baseline has fewer Elasticsearch CPU settings") from exc
    out.append(line)
try:
    next(baseline_cpu)
except StopIteration:
    pass
else:
    raise SystemExit("baseline has more Elasticsearch CPU settings")
path.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
git add "${VALUES_FILE}"
git commit -m "scenario: remove CPU throttle after failed upgrade (run ${RUN_ID})"
if git remote get-url gitea >/dev/null 2>&1; then
  git push gitea "$REV"
fi
flow_step_end git-recover ok "detail=${ES_VERSION_TO} with normal CPU on ${REV}"

flow_step_start rollback-sync "" "command=bash scripts/upgrade_sync.sh ${RUN_ID}"
set +e
bash "${SCRIPT_DIR}/upgrade_sync.sh" "${RUN_ID}"
RECOVER_RC=$?
set -e
if [[ "$RECOVER_RC" -eq 0 ]]; then
  flow_step_end rollback-sync ok
else
  flow_step_end rollback-sync failed "detail=the re-sync did not become healthy (exit code ${RECOVER_RC})"
fi
evidence_capture_all

if [[ "$RECOVER_RC" -ne 0 ]]; then
  warn "Re-sync after revert did not reach healthy (rc=${RECOVER_RC})"
  if [[ "$FALLBACK_RESTORE" == "1" ]]; then
    log "Falling back to restore rollback path (scenario 4)"
    evidence_append_md $'- Fallback: invoking restore_rollback.sh\n'
    flow_step_start restore-rollback "Restore the pre-upgrade snapshot (fallback)" \
      actor=elasticsearch target=es01-rollback "command=bash scripts/restore_rollback.sh"
    bash "${SCRIPT_DIR}/restore_rollback.sh" || die "Restore rollback fallback failed"
    flow_step_end restore-rollback ok
    flow_run_result rolled-back
  else
    die "Cluster unsafe and SCENARIO3_FALLBACK_RESTORE=0"
  fi
else
  HEALTH="$(es_api GET "/_cluster/health" | jq -r '.status // "unknown"')"
  ok "Cluster health after config rollback: ${HEALTH}"
fi

flow_step_start evidence ""
evidence_traffic_snapshot post
evidence_traffic_report pre post
evidence_append_md $'- Result: PASS (mid-upgrade failure handled via terminate + config recovery)\n'
flow_step_end evidence ok
ok "Scenario 3 complete — evidence in ${EVIDENCE_DIR}"

# Flow events: the script reached its end (see flow_run_guard in scripts/lib/flow_events.sh).
flow_done
