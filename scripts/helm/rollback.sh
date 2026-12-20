#!/usr/bin/env bash
# Roll eck-stack back to the previous good revision with `helm rollback`.
#
#   rollback.sh run          the whole sequence (make helm-rollback)
#   rollback.sh step check   make helm-rollback-check   is a Helm rollback safe?
#   rollback.sh step apply   make helm-rollback-apply   check again, then helm rollback
#
# After `apply`: make helm-stack-wait-es, make helm-stack-wait-kb, make helm-verify.
#
# A Helm rollback puts the previous manifests back. That undoes a change the
# operator has not been able to roll out (an image that does not exist, a
# broken Kibana setting) and any change that does not move Elasticsearch to a
# newer version. It cannot undo a version upgrade once a node has started on
# the newer version: that node's data is in the new format and Elasticsearch
# does not start on older software. The check refuses in that case and points
# to make helm-rollback-restore.
#
# The revision to return to is, in this order: ROLLBACK_REVISION; the newest
# revision older than the current one that was recorded as healthy
# (generated/helm/good_revisions.tsv, written before every change and after
# every verification that passed); without any record, the newest superseded
# revision in helm history.
# shellcheck disable=SC2034  # RUNNER_* and PLAN_* are read by runner.sh and plans.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/helm/runner.sh disable=SC1091
source "${SCRIPT_DIR}/runner.sh"
# shellcheck source=scripts/helm/plans.sh disable=SC1091
source "${SCRIPT_DIR}/plans.sh"
# shellcheck source=scripts/helm/roll.sh disable=SC1091
source "${SCRIPT_DIR}/roll.sh"

DOWNGRADE_ANNOTATION="eck.k8s.elastic.co/disable-downgrade-validation"

RB_CURRENT=""
RB_REVISION=""
RB_SOURCE=""
RB_ES_VERSION=""
RB_KB_VERSION=""
RB_CURRENT_ES_VERSION=""
RB_CURRENT_KB_VERSION=""

# manifest_allows_downgrade <manifest> <Kind>: does the <Kind> resource in this
# release manifest carry the annotation that lets its spec.version go down?
manifest_allows_downgrade() {
  printf '%s\n' "$1" | awk -v kind="kind: $2" -v ann="${DOWNGRADE_ANNOTATION}" '
    /^---/ { if (is_kind && has_ann) found = 1; is_kind = 0; has_ann = 0; next }
    $0 == kind { is_kind = 1 }
    index($0, ann) > 0 { has_ann = 1 }
    END { if (is_kind && has_ann) found = 1; exit(found ? 0 : 1) }'
}

revision_value() {
  hctl get values "${STACK_RELEASE}" --namespace "${STACK_NS}" --revision "$1" --output json 2>/dev/null |
    jq -r "${2} // empty" 2>/dev/null || true
}

# rollback_target <quiet|die>: find the revision to return to. Sets RB_*.
# Returns 1 (quiet) or dies when there is nothing to roll back to.
rollback_target() {
  local on_missing="${1:-die}" point history reason=""
  RB_REVISION=""
  RB_CURRENT="$(helm_stack_revision)"
  if [[ -z "${RB_CURRENT}" ]]; then
    reason="Release ${STACK_RELEASE} is not installed — nothing to roll back"
  else
    history="$(hctl history "${STACK_RELEASE}" --namespace "${STACK_NS}" --max 50 --output json 2>/dev/null || echo '[]')"
    # The newest revision recorded as healthy that is older than the current one.
    point="$(awk -F'\t' -v cur="${RB_CURRENT}" '$1 + 0 < cur + 0 {r = $1} END {print r}' "${HELM_GOOD_REVISIONS}" 2>/dev/null || true)"
    if [[ -n "${ROLLBACK_REVISION:-}" ]]; then
      RB_REVISION="${ROLLBACK_REVISION}"
      RB_SOURCE="ROLLBACK_REVISION"
    elif [[ -n "${point}" ]]; then
      RB_REVISION="${point}"
      RB_SOURCE="the last revision recorded as healthy before revision ${RB_CURRENT}"
    elif [[ -s "${HELM_GOOD_REVISIONS}" ]]; then
      reason="Nothing to roll back to: no revision of ${STACK_RELEASE} older than ${RB_CURRENT} was recorded as healthy (set ROLLBACK_REVISION to choose one from make helm-history)"
    else
      RB_REVISION="$(printf '%s' "${history}" | jq -r --argjson cur "${RB_CURRENT}" \
        '[.[] | select(.status == "superseded" and .revision < $cur)] | last | .revision // empty')"
      RB_SOURCE="newest superseded revision in helm history"
      [[ -n "${RB_REVISION}" ]] || reason="Nothing to roll back: ${STACK_RELEASE} has no earlier revision"
    fi
    if [[ -z "${reason}" ]] &&
      ! printf '%s' "${history}" | jq -e --argjson r "${RB_REVISION}" 'any(.[]; .revision == $r)' >/dev/null 2>&1; then
      reason="Revision ${RB_REVISION} is not in the history of ${STACK_RELEASE} — see: make helm-history"
    fi
  fi
  if [[ -n "${reason}" ]]; then
    [[ "${on_missing}" == "quiet" ]] && return 1
    helm_die_detail "${reason}"
  fi
  RB_ES_VERSION="$(revision_value "${RB_REVISION}" '."eck-elasticsearch".version')"
  RB_KB_VERSION="$(revision_value "${RB_REVISION}" '."eck-kibana".version')"
  RB_CURRENT_ES_VERSION="$(revision_value "${RB_CURRENT}" '."eck-elasticsearch".version')"
  RB_CURRENT_KB_VERSION="$(revision_value "${RB_CURRENT}" '."eck-kibana".version')"
  [[ -n "${RB_ES_VERSION}" ]] ||
    helm_die_detail "Could not read the Elasticsearch version of revision ${RB_REVISION} of ${STACK_RELEASE}"
}

# Names of nodes that run a version newer than <version>: members the cluster
# reports, and pods whose Elasticsearch process has started (it may have
# rewritten its data directory even if it never joined).
newer_nodes() {
  local limit="$1" name version
  {
    helm_es_nodes
    kctl -n "${STACK_NS}" get pods -l "elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}" -o json 2>/dev/null |
      jq -r '.items[]
        | select([.status.containerStatuses[]? | select(.name == "elasticsearch")
                  | (.state.running != null) or (.restartCount > 0) or (.state.terminated != null)] | any)
        | "\(.metadata.name) \(.metadata.labels["elasticsearch.k8s.elastic.co/version"] // "")"' 2>/dev/null || true
  } | while read -r name version; do
    [[ -n "${name}" && -n "${version}" ]] || continue
    if [[ "$(helm_version_cmp "${version}" "${limit}")" == "1" ]]; then
      printf '%s %s\n' "${name}" "${version}"
    fi
  done | sort -u
}

# rollback_guard: decide whether `helm rollback` to RB_REVISION is safe.
rollback_guard() {
  local newer pending snapshot restore_version manifest missing live_es live_kb
  rollback_target die
  log "Release ${STACK_RELEASE}: revision ${RB_CURRENT} holds Elasticsearch ${RB_CURRENT_ES_VERSION:-?}"
  log "Rollback target: revision ${RB_REVISION} with Elasticsearch ${RB_ES_VERSION} (${RB_SOURCE})"
  log "Nodes that have joined the cluster:"
  helm_es_nodes | sed 's/^/    /'

  newer="$(newer_nodes "${RB_ES_VERSION}")"
  if [[ -n "${newer}" ]]; then
    snapshot="$(helm_state_get "${HELM_UPGRADE_STATE}" SNAPSHOT)"
    restore_version="$(helm_state_get "${HELM_UPGRADE_STATE}" FROM_VERSION)"
    echo "" >&2
    echo -e "${RED}helm rollback refused.${RESET}" >&2
    echo "  Revision ${RB_REVISION} of ${STACK_RELEASE} holds Elasticsearch ${RB_ES_VERSION}, but these nodes already" >&2
    echo "  started on a newer version:" >&2
    printf '%s\n' "${newer}" | sed 's/^/      /' >&2
    echo "  Elasticsearch cannot be downgraded in place. A node that has started on the newer version" >&2
    echo "  has upgraded its data directory and the cluster state; ${RB_ES_VERSION} cannot read them, so a" >&2
    echo "  Helm rollback would leave nodes that never start. Helm can put the old manifest back, but" >&2
    echo "  not the old data." >&2
    echo "  The way back is a restore: make helm-rollback-restore reinstalls ${restore_version:-the previous version}" >&2
    echo "  and restores ${snapshot:-the pre-upgrade snapshot} from MinIO." >&2
    helm_die_detail "Refused: $(printf '%s' "${newer}" | grep -c .) node(s) already started on a version newer than ${RB_ES_VERSION} ($(printf '%s' "${newer}" | tr '\n' ',' | sed 's/,$//; s/,/, /g')). Elasticsearch cannot be downgraded in place — use make helm-rollback-restore"
  fi

  # The operator's webhooks refuse a lower spec.version on Elasticsearch and on
  # Kibana unless the resource carries this annotation; it must be in the
  # manifest Helm puts back. Helm applies the resources one by one, so a
  # refusal half way would leave Elasticsearch rolled back and Kibana not.
  manifest="$(hctl get manifest "${STACK_RELEASE}" --namespace "${STACK_NS}" --revision "${RB_REVISION}" 2>/dev/null || true)"
  missing=""
  # What counts is the version the live resources ask for now; after a failed
  # rollback that can differ from the values of the newest revision.
  live_es="$(kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o jsonpath='{.spec.version}' 2>/dev/null || true)"
  live_kb="$(kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o jsonpath='{.spec.version}' 2>/dev/null || true)"
  live_es="${live_es:-${RB_CURRENT_ES_VERSION:-${RB_ES_VERSION}}}"
  live_kb="${live_kb:-${RB_CURRENT_KB_VERSION}}"
  if [[ "$(helm_version_cmp "${live_es}" "${RB_ES_VERSION}")" == "1" ]] &&
    ! manifest_allows_downgrade "${manifest}" Elasticsearch; then
    missing="Elasticsearch"
  fi
  if [[ -n "${RB_KB_VERSION}" && -n "${live_kb}" &&
    "$(helm_version_cmp "${live_kb}" "${RB_KB_VERSION}")" == "1" ]] &&
    ! manifest_allows_downgrade "${manifest}" Kibana; then
    missing="${missing:+${missing} and }Kibana"
  fi
  if [[ -n "${missing}" ]]; then
    helm_die_detail "Revision ${RB_REVISION} holds ${missing} without the ${DOWNGRADE_ANNOTATION} annotation (helm/values/eck-stack.yaml), so the operator's webhook would refuse the lower version. Apply the old version with the current values instead: make helm-stack-apply HELM_ES_VERSION=${RB_ES_VERSION} HELM_KB_VERSION=${RB_KB_VERSION:-${RB_ES_VERSION}}"
  fi

  pending="$(kctl -n "${STACK_NS}" get pods -l "elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}" -o json 2>/dev/null |
    jq -r '[.items[] | select([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any | not)
            | .metadata.name] | join(", ")' 2>/dev/null || true)"
  RB_SUMMARY="revision ${RB_CURRENT} (Elasticsearch ${RB_CURRENT_ES_VERSION:-?}) → revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION}); no node has started on a newer version${pending:+; pods not ready: ${pending}}"
}

step_check() {
  helm_require_cluster
  rollback_guard
  helm_step_detail "A Helm rollback is safe: ${RB_SUMMARY}"
}

step_apply() {
  local after
  helm_require_cluster
  rollback_guard
  helm_clear_pending "${STACK_RELEASE}" "${STACK_NS}"
  roll_seed_write
  log "helm rollback ${STACK_RELEASE} ${RB_REVISION} -n ${STACK_NS}"
  if ! hctl rollback "${STACK_RELEASE}" "${RB_REVISION}" --namespace "${STACK_NS}" \
    --description "Rollback to revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION})"; then
    # Helm applies the resources one by one: some may already be back on the
    # old manifest. Say so, because the release is now marked failed.
    helm_die_detail "helm rollback of ${STACK_RELEASE} to revision ${RB_REVISION} failed; the release is marked failed and may be half rolled back (Elasticsearch spec.version $(kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o jsonpath='{.spec.version}' 2>/dev/null || echo '?'), Kibana spec.version $(kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o jsonpath='{.spec.version}' 2>/dev/null || echo '?')). Put the old version back with the current values: make helm-stack-apply HELM_ES_VERSION=${RB_ES_VERSION} HELM_KB_VERSION=${RB_KB_VERSION:-${RB_ES_VERSION}}"
  fi
  after="$(helm_stack_revision)"
  if [[ -f "${HELM_UPGRADE_STATE}" ]]; then
    helm_state_set "${HELM_UPGRADE_STATE}" STATUS rolled-back
    helm_state_set "${HELM_UPGRADE_STATE}" ROLLED_BACK_TO "${RB_REVISION}"
  fi
  helm_step_detail "helm rollback done: ${STACK_RELEASE} is at revision ${after}, a copy of revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION}, Kibana ${RB_KB_VERSION:-?}); the operator now puts the pods back"
}

rollback_run() {
  helm_require_cluster
  if rollback_target quiet; then
    PLAN_ROLLBACK_TO="revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION})"
  fi
  RUNNER_PLAN="$(plan_build rollback-check helm-rollback recover-elasticsearch recover-kibana verify-stack=verify history)"
  RUNNER_LABEL="make helm-rollback"
  RUNNER_FAIL_HINT="  Where it stands: make helm-upgrade-status
  If nodes already run the newer version, the way back is: make helm-rollback-restore"
  runner_start rollback "Roll ${STACK_RELEASE} back to ${PLAN_ROLLBACK_TO}" \
    "from=${RB_CURRENT_ES_VERSION:-}" "to=${RB_ES_VERSION:-}" "command=make helm-rollback"
  runner_run_all
  runner_finish ok "make helm-rollback: ${STACK_RELEASE} is back on Elasticsearch $(helm_release_value "${STACK_RELEASE}" "${STACK_NS}" '."eck-elasticsearch".version') at revision $(helm_stack_revision) in $(runner_elapsed)"
}

case "${1:-}" in
  run) rollback_run ;;
  step)
    case "${2:-}" in
      check) step_check ;;
      apply) step_apply ;;
      *) die "Usage: $0 step <check|apply>" ;;
    esac
    ;;
  *) die "Usage: $0 run | step <check|apply>" ;;
esac
