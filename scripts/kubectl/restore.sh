#!/usr/bin/env bash
# Roll back by restore: the way back once Elasticsearch nodes have started on
# the newer version and `make kubectl-rollback` is refused.
#
#   restore.sh run            the whole sequence (make kubectl-rollback-restore)
#   restore.sh step check     make kubectl-restore-check     find and check the restore point
#   restore.sh step restore   make kubectl-restore-snapshot  restore the snapshot through the API
#   restore.sh step verify    make kubectl-restore-verify    document counts against the baseline
#   restore.sh step kibana    make kubectl-stack             bring Kibana back
#
# The sequence deletes Elasticsearch and Kibana with `kubectl delete -f` (the
# operator deletes the nodes and their volumes), applies the manifests again
# with the version recorded before the upgrade,
# registers the repository on the MinIO data that was kept, restores the
# pre-upgrade snapshot, compares document counts with the counts recorded when
# that snapshot was taken, and brings Kibana and the app back.
#
# Settings:
#   RESTORE_VERSION   version to reinstall (default: FROM_VERSION of the last upgrade)
#   SNAPSHOT_NAME     snapshot to restore (default: the last upgrade's pre-upgrade snapshot)
#   FORCE=1           do not ask before removing the stack
# shellcheck disable=SC2034  # RUNNER_* and PLAN_* are read by runner.sh and plans.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/kubectl/runner.sh disable=SC1091
source "${SCRIPT_DIR}/runner.sh"
# shellcheck source=scripts/kubectl/plans.sh disable=SC1091
source "${SCRIPT_DIR}/plans.sh"

RESTORE_STATE="${KUBECTL_GEN_DIR}/restore.env"
RESTORE_TIMEOUT="${KUBECTL_RESTORE_TIMEOUT:-900}"
# Every index and data stream in the snapshot that is not a system one. Not
# "orders-*": an index that ILM has shrunk is stored as shrink-<id>-orders-N.
RESTORE_INDICES="${KUBECTL_RESTORE_INDICES:-*,-.*}"
ES_NODE_COUNT=$((ES_MASTER_COUNT + ES_DATA_COUNT))

rstate() { kc_state_get "${RESTORE_STATE}" "$1"; }

# What to restore: explicit settings first, then the record of the last upgrade.
restore_point() {
  RESTORE_TO_VERSION="${RESTORE_VERSION:-$(kc_state_get "${KUBECTL_UPGRADE_STATE}" FROM_VERSION)}"
  RESTORE_SNAPSHOT="${SNAPSHOT_NAME:-$(kc_state_get "${KUBECTL_UPGRADE_STATE}" SNAPSHOT)}"
  RESTORE_BASELINE="${KUBECTL_GEN_DIR}/snapshots/${RESTORE_SNAPSHOT}.docs.json"
  RESTORE_BASELINE_MODE="at-least"
  if [[ "${RESTORE_SNAPSHOT}" == "$(kc_state_get "${KUBECTL_UPGRADE_STATE}" SNAPSHOT)" ]]; then
    RESTORE_BASELINE_MODE="$(kc_state_get "${KUBECTL_UPGRADE_STATE}" DOCS_BASELINE_MODE)"
    RESTORE_BASELINE_MODE="${RESTORE_BASELINE_MODE:-at-least}"
  fi
}

load_restore() {
  RESTORE_TO_VERSION="$(rstate VERSION)"
  RESTORE_SNAPSHOT="$(rstate SNAPSHOT)"
  RESTORE_BASELINE="$(rstate DOCS_BASELINE)"
  RESTORE_BASELINE_MODE="$(rstate DOCS_BASELINE_MODE)"
  [[ -n "${RESTORE_TO_VERSION}" && -n "${RESTORE_SNAPSHOT}" ]] ||
    die "No restore point found in generated/kubectl/restore.env — run: make kubectl-restore-check"
}

step_check() {
  local snap state version current note features=""
  kc_require_cluster
  restore_point
  if [[ -z "${RESTORE_TO_VERSION}" || -z "${RESTORE_SNAPSHOT}" ]]; then
    kc_die_detail "No upgrade is recorded in generated/kubectl/upgrade.env. Set RESTORE_VERSION and SNAPSHOT_NAME (make kubectl-snapshot-list shows the snapshots)"
  fi
  kc_service_ready "${MINIO_NS}" minio ||
    kc_die_detail "MinIO is not running: the snapshots are not reachable — run: make kubectl-minio"

  # Ask the running cluster about the snapshot while it still exists.
  snap="$(ES_API_TIMEOUT=20 es GET "/_snapshot/${SNAPSHOT_REPO}/${RESTORE_SNAPSHOT}" 2>/dev/null || true)"
  state="$(printf '%s' "${snap}" | jq -r '.snapshots[0].state // empty' 2>/dev/null || true)"
  version="$(printf '%s' "${snap}" | jq -r '.snapshots[0].version // empty' 2>/dev/null || true)"
  if [[ -n "${state}" ]]; then
    [[ "${state}" == "SUCCESS" ]] ||
      kc_die_detail "Snapshot ${RESTORE_SNAPSHOT} is in state ${state}, not SUCCESS — nothing was removed"
    if [[ "$(kc_version_cmp "${version}" "${RESTORE_TO_VERSION}")" == "1" ]]; then
      kc_die_detail "Snapshot ${RESTORE_SNAPSHOT} was taken on ${version}; it cannot be restored into ${RESTORE_TO_VERSION} — nothing was removed"
    fi
    note="snapshot ${RESTORE_SNAPSHOT} is SUCCESS, taken on ${version}"
    features="$(printf '%s' "${snap}" | jq -r '[.snapshots[0].feature_states[]?.feature_name] | sort | join(",")' 2>/dev/null || true)"
    note="${note}, feature states: ${features:-none}"
  elif printf '%s' "${snap}" | jq -e '.error' >/dev/null 2>&1; then
    kc_die_detail "Snapshot ${RESTORE_SNAPSHOT} was not found in repository ${SNAPSHOT_REPO} — nothing was removed (make kubectl-snapshot-list)"
  else
    warn "Elasticsearch does not answer, so the snapshot cannot be checked now; relying on the record of the upgrade"
    note="snapshot ${RESTORE_SNAPSHOT} as recorded by the upgrade (Elasticsearch is not reachable to confirm)"
  fi
  if [[ ! -s "${RESTORE_BASELINE}" ]]; then
    warn "No document counts were recorded for ${RESTORE_SNAPSHOT}; the restore will be checked for presence only"
    RESTORE_BASELINE=""
  fi

  current="$(kc_es_versions | tr '\n' ' ' | sed 's/ $//')"
  kc_gen_dirs
  rm -f "${RESTORE_STATE}"
  kc_state_set "${RESTORE_STATE}" VERSION "${RESTORE_TO_VERSION}"
  kc_state_set "${RESTORE_STATE}" SNAPSHOT "${RESTORE_SNAPSHOT}"
  kc_state_set "${RESTORE_STATE}" DOCS_BASELINE "${RESTORE_BASELINE}"
  kc_state_set "${RESTORE_STATE}" DOCS_BASELINE_MODE "${RESTORE_BASELINE_MODE}"
  kc_state_set "${RESTORE_STATE}" FROM_VERSION "${current}"
  kc_state_set "${RESTORE_STATE}" STATUS checked
  kc_step_detail "Restore point: reinstall ${RESTORE_TO_VERSION} (nodes now run ${current:-unknown}); ${note}${RESTORE_BASELINE:+; baseline $(kc_doc_totals "$(cat "${RESTORE_BASELINE}")")}"
}

step_restore() {
  local version existing state body resp start now health active indices
  local kibana_now snap features kibana_expected kibana_missing skipped wanted
  load_restore
  kc_require_cluster
  version="$(es GET "/" 2>/dev/null | jq -r '.version.number // empty' 2>/dev/null || true)"
  [[ "${version}" == "${RESTORE_TO_VERSION}" ]] ||
    kc_die_detail "Elasticsearch answers with version '${version:-unreachable}', expected the reinstalled ${RESTORE_TO_VERSION} — run: make kubectl-stack-wait-es"
  existing="$(kc_user_doc_counts | jq -r 'length')"
  if [[ "${existing}" != "0" ]]; then
    kc_die_detail "The cluster already holds ${existing} workload index(es). The snapshot is restored into a freshly installed cluster only (make kubectl-stack-remove, then make kubectl-stack-apply KUBECTL_STACK_KIBANA=0)"
  fi
  state="$(es GET "/_snapshot/${SNAPSHOT_REPO}/${RESTORE_SNAPSHOT}" 2>/dev/null | jq -r '.snapshots[0].state // empty' 2>/dev/null || true)"
  [[ "${state}" == "SUCCESS" ]] ||
    kc_die_detail "Snapshot ${RESTORE_SNAPSHOT} is '${state:-not found}' in repository ${SNAPSHOT_REPO} on the new cluster — run: make kubectl-snapshot-setup"

  # What is restored, and how each part is handled:
  #
  #   workload indices and data streams   by name ("*,-.*": everything that is
  #                                       not a system or hidden index)
  #   cluster state                       include_global_state: index templates,
  #                                       ILM and SLM policies, settings
  #   Kibana's system indices (.kibana*,  as the "kibana" feature state. System
  #   .apm-*, .ds-.workflows-*)           indices cannot be restored by name, and
  #                                       a feature state replaces whatever the
  #                                       feature has now. So Kibana must not be
  #                                       running: it would have created indices
  #                                       of its own and would be writing to them.
  #   other feature states in the         left out. "security" would bring back
  #   snapshot (security, ...)            tokens and keys of the cluster that was
  #                                       removed; users and roles of this path
  #                                       come from the manifests and Secrets.
  kibana_now="$(kctl -n "${STACK_NS}" get kibana -o name 2>/dev/null | grep -c . || true)"
  if [[ "${kibana_now}" != "0" ]]; then
    kc_die_detail "Kibana ${KB_NAME} exists in ${STACK_NS}. Its saved objects are restored as a feature state, which replaces the .kibana indices under a running Kibana. Install the stack without it first (make kubectl-stack-apply KUBECTL_STACK_KIBANA=0), restore, then make kubectl-stack"
  fi
  snap="$(es GET "/_snapshot/${SNAPSHOT_REPO}/${RESTORE_SNAPSHOT}" 2>/dev/null || true)"
  features="$(printf '%s' "${snap}" | jq -c '[.snapshots[0].feature_states[]?.feature_name]' 2>/dev/null || echo '[]')"
  kibana_expected="$(printf '%s' "${snap}" |
    jq -c '[.snapshots[0].feature_states[]? | select(.feature_name == "kibana") | .indices[]]' 2>/dev/null || echo '[]')"
  skipped="$(printf '%s' "${features}" | jq -r 'map(select(. != "kibana")) | join(", ")')"
  if [[ "${kibana_expected}" == "[]" ]]; then
    warn "Snapshot ${RESTORE_SNAPSHOT} holds no Kibana feature state; Kibana will start with empty saved objects"
    wanted='["none"]'
  else
    wanted='["kibana"]'
  fi
  body="$(jq -nc --arg indices "${RESTORE_INDICES}" --argjson features "${wanted}" \
    '{indices: $indices, include_global_state: true, feature_states: $features, include_aliases: true}')"
  log "POST /_snapshot/${SNAPSHOT_REPO}/${RESTORE_SNAPSHOT}/_restore ${body}"
  resp="$(es_must "restore of ${RESTORE_SNAPSHOT}" POST "/_snapshot/${SNAPSHOT_REPO}/${RESTORE_SNAPSHOT}/_restore?wait_for_completion=false" "${body}")"
  printf '%s' "${resp}" | jq -e '.accepted == true' >/dev/null ||
    kc_die_detail "The restore of ${RESTORE_SNAPSHOT} was not accepted: ${resp}"

  start="$(date +%s)"
  while true; do
    health="$(es GET "/_cluster/health" 2>/dev/null | jq -r '"\(.status) \(.initializing_shards) \(.unassigned_shards) \(.active_shards)"' 2>/dev/null || true)"
    active="$(es GET "/_cat/recovery?active_only=true&format=json" 2>/dev/null | jq -r 'length' 2>/dev/null || echo "?")"
    indices="$(kc_user_doc_counts 2>/dev/null | jq -r 'length' 2>/dev/null || echo 0)"
    log "  restoring: health ${health:-unknown} (status, initializing, unassigned, active shards), ${active} recoveries running, ${indices} workload indices"
    if [[ "${health}" == green\ 0\ 0\ * && "${active}" == "0" && "${indices}" != "0" ]]; then
      break
    fi
    now="$(date +%s)"
    if [[ $((now - start)) -ge "${RESTORE_TIMEOUT}" ]]; then
      kc_die_detail "Timed out after ${RESTORE_TIMEOUT}s waiting for the restore of ${RESTORE_SNAPSHOT} (health ${health:-unknown})"
    fi
    sleep 3
  done
  # The Kibana feature state: every system index the snapshot lists for it must
  # be back, by name. They are not all called .kibana*.
  kibana_missing="$(es GET "/_cat/indices?format=json&h=index&expand_wildcards=all" 2>/dev/null |
    jq -r --argjson expected "${kibana_expected}" \
      'if type == "array" then ($expected - map(.index)) | join(", ") else "the index list could not be read" end' 2>/dev/null ||
    echo "the index list could not be read")"
  if [[ -n "${kibana_missing}" ]]; then
    kc_die_detail "The Kibana feature state of ${RESTORE_SNAPSHOT} was not restored completely; missing: ${kibana_missing}"
  fi
  kc_state_set "${RESTORE_STATE}" STATUS restored
  kc_step_detail "Snapshot ${RESTORE_SNAPSHOT} restored into ${RESTORE_TO_VERSION}: ${indices} workload indices, the cluster state, and the Kibana feature state ($(printf '%s' "${kibana_expected}" | jq -r 'length') system indices, all present, restored while no Kibana was running)${skipped:+; feature states left out on purpose: ${skipped}}; cluster green in $(kc_fmt_duration $(($(date +%s) - start)))"
}

step_verify() {
  local counts file
  load_restore
  kc_require_cluster
  counts="$(kc_user_doc_counts)"
  file="$(kc_run_dir)/docs-restored.json"
  printf '%s\n' "${counts}" >"${file}"
  if [[ -z "${RESTORE_BASELINE}" || ! -s "${RESTORE_BASELINE}" ]]; then
    [[ "$(printf '%s' "${counts}" | jq -r 'length')" != "0" ]] ||
      kc_die_detail "No workload index was restored"
    kc_step_detail "Restored without a recorded baseline to compare with: $(kc_doc_totals "${counts}")"
    return 0
  fi
  log "Document counts: baseline of ${RESTORE_SNAPSHOT} against the restored cluster (${RESTORE_BASELINE_MODE:-at-least})"
  if ! kc_compare_doc_counts "${RESTORE_BASELINE}" "${file}" "${RESTORE_BASELINE_MODE:-at-least}" | sed 's/^/    /'; then
    kc_die_detail "Document counts do not match the baseline of ${RESTORE_SNAPSHOT}: baseline $(kc_doc_totals "$(cat "${RESTORE_BASELINE}")"), restored $(kc_doc_totals "${counts}")"
  fi
  kc_state_set "${RESTORE_STATE}" STATUS verified
  if [[ "${RESTORE_BASELINE_MODE}" == "exact" ]]; then
    kc_step_detail "Document counts match the baseline of ${RESTORE_SNAPSHOT} exactly in all $(jq -r 'length' "${RESTORE_BASELINE}") indices: $(kc_doc_totals "${counts}")"
  else
    kc_step_detail "No index has fewer documents than the baseline of ${RESTORE_SNAPSHOT} (the app was writing when it was taken): baseline $(kc_doc_totals "$(cat "${RESTORE_BASELINE}")"), restored $(kc_doc_totals "${counts}")"
  fi
}

step_kibana() {
  load_restore
  kc_require_cluster
  log "Bringing Kibana back: kubectl apply of the full set of manifests"
  KUBECTL_ES_VERSION="${RESTORE_TO_VERSION}" KUBECTL_KB_VERSION="${RESTORE_TO_VERSION}" \
    KUBECTL_STACK_DESCRIPTION="Kibana back on ${RESTORE_TO_VERSION} after the restore of ${RESTORE_SNAPSHOT}" \
    KUBECTL_STEP_DETAIL_FILE="" bash "${SCRIPT_DIR}/stack.sh" apply
  KUBECTL_KB_VERSION="${RESTORE_TO_VERSION}" bash "${SCRIPT_DIR}/stack.sh" wait-kb
  if [[ -f "${KUBECTL_UPGRADE_STATE}" ]]; then
    kc_state_set "${KUBECTL_UPGRADE_STATE}" STATUS restored
  fi
  kc_step_detail "Kibana ${KB_NAME} available on ${RESTORE_TO_VERSION} with the restored saved objects; applied manifests at revision $(kc_stack_revision)"
}

restore_run() {
  local answer keys=()
  kc_require_cluster
  restore_point
  PLAN_RESTORE_VERSION="${RESTORE_TO_VERSION:-the previous version}"
  PLAN_SNAPSHOT="${RESTORE_SNAPSHOT:-the pre-upgrade snapshot}"
  plan_app_state

  if [[ "${FORCE:-0}" != "1" && "${GATED_YES:-0}" != "1" ]]; then
    echo -e "${YELLOW}make kubectl-rollback-restore deletes Elasticsearch ${ES_NAME} and Kibana ${KB_NAME}: the nodes and their data volumes are deleted.${RESET}"
    echo "  It then reinstalls ${PLAN_RESTORE_VERSION} and restores ${PLAN_SNAPSHOT} from MinIO."
    [[ -t 0 ]] || die "Not a terminal — rerun with FORCE=1 to confirm"
    read -r -p "  Type 'restore' to continue: " answer
    [[ "${answer}" == "restore" ]] || die "Stopped; nothing was changed"
  fi

  keys=(restore-check)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    keys+=(app-stop)
  fi
  keys+=(stack-remove stack-install start-elasticsearch snapshot-repo restore verify-restore start-kibana app-start verify-stack=verify access history)
  RUNNER_PLAN="$(plan_build "${keys[@]}")"
  RUNNER_LABEL="make kubectl-rollback-restore"
  RUNNER_FAIL_HINT="  Every step can be rerun on its own; the snapshots in MinIO are not touched by this run.
  Where it stands: make kubectl-upgrade-status"
  runner_start rollback "Roll back by restore: reinstall ${PLAN_RESTORE_VERSION} and restore ${PLAN_SNAPSHOT}" \
    "to=${RESTORE_TO_VERSION:-}" "command=make kubectl-rollback-restore"
  runner_run_all
  runner_finish ok "make kubectl-rollback-restore: ${ES_NAME} is on $(rstate VERSION) with the data of $(rstate SNAPSHOT) in $(runner_elapsed)"
}

case "${1:-}" in
  run) restore_run ;;
  step)
    case "${2:-}" in
      check) step_check ;;
      restore) step_restore ;;
      verify) step_verify ;;
      kibana) step_kibana ;;
      *) die "Usage: $0 step <check|restore|verify|kibana>" ;;
    esac
    ;;
  *) die "Usage: $0 run | step <check|restore|verify|kibana>" ;;
esac
