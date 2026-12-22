#!/usr/bin/env bash
# Roll the stack back to the previous good revision by applying its saved
# manifests again with `kubectl apply`.
#
#   rollback.sh run          the whole sequence (make kubectl-rollback)
#   rollback.sh step check   make kubectl-rollback-check   is applying the old manifests safe?
#   rollback.sh step apply   make kubectl-rollback-apply   check again, then kubectl apply
#
# After `apply`: make kubectl-stack-wait-es, make kubectl-stack-wait-kb, make kubectl-verify.
#
# kubectl has no rollback for Elasticsearch and Kibana resources (`kubectl
# rollout undo` only knows Deployments, StatefulSets and DaemonSets), and the
# cluster does not keep earlier versions of an object. Going back means
# applying the earlier files again, so this path saves every apply under
# generated/kubectl/applied/<revision>/.
#
# That undoes a change the operator has not been able to roll out (an image
# that does not exist, a broken Kibana setting) and any change that does not
# move Elasticsearch to a newer version. It cannot undo a version upgrade once
# a node has started on the newer version: that node's data is in the new
# format and Elasticsearch does not start on older software. The check refuses
# in that case and points to make kubectl-rollback-restore.
#
# The revision to return to is, in this order: ROLLBACK_REVISION; the newest
# revision older than the current one that was recorded as healthy
# (generated/kubectl/good_revisions.tsv, written before every change and after
# every verification that passed).
# shellcheck disable=SC2034  # RUNNER_* and PLAN_* are read by runner.sh and plans.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/kubectl/runner.sh disable=SC1091
source "${SCRIPT_DIR}/runner.sh"
# shellcheck source=scripts/kubectl/plans.sh disable=SC1091
source "${SCRIPT_DIR}/plans.sh"
# shellcheck source=scripts/kubectl/roll.sh disable=SC1091
source "${SCRIPT_DIR}/roll.sh"

DOWNGRADE_ANNOTATION="eck.k8s.elastic.co/disable-downgrade-validation"

RB_CURRENT=""
RB_REVISION=""
RB_SOURCE=""
RB_ES_VERSION=""
RB_KB_VERSION=""
RB_CURRENT_ES_VERSION=""
RB_CURRENT_KB_VERSION=""

# manifest_allows_downgrade <file>: does this manifest carry the annotation
# that lets its spec.version go down?
manifest_allows_downgrade() {
  [[ -f "$1" ]] && grep -q -E "^[[:space:]]+${DOWNGRADE_ANNOTATION//./\\.}:[[:space:]]*\"?true\"?[[:space:]]*\$" "$1"
}

# rollback_target <quiet|die>: find the revision to return to. Sets RB_*.
# Returns 1 (quiet) or dies when there is nothing to roll back to.
rollback_target() {
  local on_missing="${1:-die}" point reason=""
  RB_REVISION=""
  RB_CURRENT="$(kc_stack_revision)"
  if [[ -z "${RB_CURRENT}" ]]; then
    reason="Elasticsearch ${ES_NAME} is not installed, or no apply was recorded — nothing to roll back"
  else
    # The newest revision recorded as healthy that is older than the current one.
    point="$(awk -F'\t' -v cur="${RB_CURRENT}" '$1 + 0 < cur + 0 {r = $1} END {print r}' "${KUBECTL_GOOD_REVISIONS}" 2>/dev/null || true)"
    if [[ -n "${ROLLBACK_REVISION:-}" ]]; then
      RB_REVISION="${ROLLBACK_REVISION}"
      RB_SOURCE="ROLLBACK_REVISION"
    elif [[ -n "${point}" ]]; then
      RB_REVISION="${point}"
      RB_SOURCE="the last revision recorded as healthy before revision ${RB_CURRENT}"
    else
      reason="Nothing to roll back to: no revision older than ${RB_CURRENT} was recorded as healthy (set ROLLBACK_REVISION to choose one from make kubectl-history)"
    fi
    if [[ -z "${reason}" ]] && ! kc_revision_exists "${RB_REVISION}"; then
      reason="Revision ${RB_REVISION} has no saved manifests under generated/kubectl/applied/ — see: make kubectl-history"
    fi
    if [[ -z "${reason}" && "$((10#${RB_REVISION}))" -ge "$((10#${RB_CURRENT}))" ]]; then
      reason="Revision ${RB_REVISION} is not older than the current revision ${RB_CURRENT} — see: make kubectl-history"
    fi
  fi
  if [[ -n "${reason}" ]]; then
    [[ "${on_missing}" == "quiet" ]] && return 1
    kc_die_detail "${reason}"
  fi
  RB_ES_VERSION="$(kc_revision_meta "${RB_REVISION}" ES_VERSION)"
  RB_KB_VERSION="$(kc_revision_meta "${RB_REVISION}" KB_VERSION)"
  RB_CURRENT_ES_VERSION="$(kc_revision_meta "${RB_CURRENT}" ES_VERSION)"
  RB_CURRENT_KB_VERSION="$(kc_revision_meta "${RB_CURRENT}" KB_VERSION)"
  [[ -n "${RB_ES_VERSION}" ]] ||
    kc_die_detail "Could not read the Elasticsearch version of revision ${RB_REVISION}"
}

# Names of nodes that run a version newer than <version>: members the cluster
# reports, and pods whose Elasticsearch process has started (it may have
# rewritten its data directory even if it never joined).
newer_nodes() {
  local limit="$1" name version
  {
    kc_es_nodes
    kctl -n "${STACK_NS}" get pods -l "elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}" -o json 2>/dev/null |
      jq -r '.items[]
        | select([.status.containerStatuses[]? | select(.name == "elasticsearch")
                  | (.state.running != null) or (.restartCount > 0) or (.state.terminated != null)] | any)
        | "\(.metadata.name) \(.metadata.labels["elasticsearch.k8s.elastic.co/version"] // "")"' 2>/dev/null || true
  } | while read -r name version; do
    [[ -n "${name}" && -n "${version}" ]] || continue
    if [[ "$(kc_version_cmp "${version}" "${limit}")" == "1" ]]; then
      printf '%s %s\n' "${name}" "${version}"
    fi
  done | sort -u
}

# kibana_migrated_version: the newest Kibana version that has migrated the
# saved objects of this cluster. Kibana leaves an alias .kibana_<version> on
# its index for every version that did; an older Kibana refuses to start
# ("The .kibana_<version> alias refers to a newer version of Kibana").
# Returns 1 when Elasticsearch is not reachable to check.
kibana_migrated_version() {
  local aliases version newest=""
  es GET "/" 2>/dev/null | jq -e '.version.number' >/dev/null 2>&1 || return 1
  aliases="$(es GET "/_alias/.kibana_*" 2>/dev/null || true)"
  while read -r version; do
    [[ -n "${version}" ]] || continue
    if [[ -z "${newest}" || "$(kc_version_cmp "${version}" "${newest}")" == "1" ]]; then
      newest="${version}"
    fi
  done < <(printf '%s' "${aliases}" |
    jq -r 'if type == "object" and (has("error") | not) then
             [.[] | (.aliases // {}) | keys[] | select(test("^\\.kibana_[0-9]+\\.[0-9]+\\.[0-9]+$")) | sub("^\\.kibana_"; "")]
             | unique | .[]
           else empty end' 2>/dev/null || true)
  printf '%s' "${newest}"
}

# newer_kibana_seen <version>: newest Kibana version above <version> seen on
# the live resource, a started Kibana pod, or an applied revision since the
# last removal. Used to fail closed when Elasticsearch is unreachable and
# .kibana_* aliases cannot be read.
newer_kibana_seen() {
  local limit="$1" version newest="" rev
  while read -r version; do
    [[ -n "${version}" ]] || continue
    if [[ "$(kc_version_cmp "${version}" "${limit}")" == "1" ]] &&
      [[ -z "${newest}" || "$(kc_version_cmp "${version}" "${newest}")" == "1" ]]; then
      newest="${version}"
    fi
  done < <({
    kc_live_kb_version
    printf '%s\n' "${RB_CURRENT_KB_VERSION:-}"
    kctl -n "${STACK_NS}" get pods -l "kibana.k8s.elastic.co/name=${KB_NAME}" -o json 2>/dev/null |
      jq -r '.items[]
        | select([.status.containerStatuses[]? | select(.name == "kibana")
                  | (.state.running != null) or (.restartCount > 0) or (.state.terminated != null)] | any)
        | (.metadata.labels["kibana.k8s.elastic.co/version"] // empty)' 2>/dev/null || true
    while read -r rev; do
      [[ -n "${rev}" ]] && kc_revision_meta "${rev}" KB_VERSION
    done < <(awk -F'\t' '$3 == "removed" { split("", r); n = 0; next } $3 == "applied" { r[++n] = $1 } END { for (i = 1; i <= n; i++) print r[i] }' "${KUBECTL_APPLIED_LOG}" 2>/dev/null || true)
  })
  printf '%s' "${newest}"
}

# rollback_guard: decide whether applying the manifests of RB_REVISION is safe.
rollback_guard() {
  local newer pending snapshot restore_version dir missing live_es live_kb kb_migrated="" kb_seen=""
  rollback_target die
  log "Applied now: revision ${RB_CURRENT} with Elasticsearch ${RB_CURRENT_ES_VERSION:-?}"
  log "Rollback target: revision ${RB_REVISION} with Elasticsearch ${RB_ES_VERSION} (${RB_SOURCE})"
  log "Nodes that have joined the cluster:"
  kc_es_nodes | sed 's/^/    /'

  newer="$(newer_nodes "${RB_ES_VERSION}")"
  if [[ -n "${newer}" ]]; then
    snapshot="$(kc_state_get "${KUBECTL_UPGRADE_STATE}" SNAPSHOT)"
    restore_version="$(kc_state_get "${KUBECTL_UPGRADE_STATE}" FROM_VERSION)"
    echo "" >&2
    echo -e "${RED}Rollback refused.${RESET}" >&2
    echo "  Revision ${RB_REVISION} holds Elasticsearch ${RB_ES_VERSION}, but these nodes already" >&2
    echo "  started on a newer version:" >&2
    printf '%s\n' "${newer}" | sed 's/^/      /' >&2
    echo "  Elasticsearch cannot be downgraded in place. A node that has started on the newer version" >&2
    echo "  has upgraded its data directory and the cluster state; ${RB_ES_VERSION} cannot read them, so" >&2
    echo "  applying the old manifests would leave nodes that never start. kubectl can put the old" >&2
    echo "  manifest back, but not the old data." >&2
    echo "  The way back is a restore: make kubectl-rollback-restore reinstalls ${restore_version:-the previous version}" >&2
    echo "  and restores ${snapshot:-the pre-upgrade snapshot} from MinIO." >&2
    kc_die_detail "Refused: $(printf '%s' "${newer}" | grep -c .) node(s) already started on a version newer than ${RB_ES_VERSION} ($(printf '%s' "${newer}" | tr '\n' ',' | sed 's/,$//; s/,/, /g')). Elasticsearch cannot be downgraded in place — use make kubectl-rollback-restore"
  fi

  # Kibana cannot go back either once a newer Kibana has started: it migrated
  # the saved objects, and the older version refuses to start on them.
  if ! kb_migrated="$(kibana_migrated_version)"; then
    kb_migrated=""
    if [[ -n "${RB_KB_VERSION}" ]]; then
      kb_seen="$(newer_kibana_seen "${RB_KB_VERSION}")"
      if [[ -n "${kb_seen}" ]]; then
        kc_die_detail "Refused: Elasticsearch is not reachable at ${ES_URL} to check whether Kibana ${kb_seen} migrated the saved objects (.kibana_* aliases), and revision ${RB_REVISION} lowers Kibana to ${RB_KB_VERSION}"
      fi
    fi
  fi
  if [[ -n "${RB_KB_VERSION}" && -n "${kb_migrated}" &&
    "$(kc_version_cmp "${kb_migrated}" "${RB_KB_VERSION}")" == "1" ]]; then
    echo "" >&2
    echo -e "${RED}Rollback refused.${RESET}" >&2
    echo "  Revision ${RB_REVISION} holds Kibana ${RB_KB_VERSION}, but Kibana ${kb_migrated} has already run here and" >&2
    echo "  migrated the saved objects (alias .kibana_${kb_migrated}). Kibana ${RB_KB_VERSION} refuses to start on" >&2
    echo "  them, so applying the old manifests would leave Kibana in CrashLoopBackOff." >&2
    echo "  Either keep Kibana on ${kb_migrated} and change only Elasticsearch:" >&2
    echo "    make kubectl-stack-apply KUBECTL_ES_VERSION=${RB_ES_VERSION} KUBECTL_KB_VERSION=${kb_migrated}" >&2
    echo "  or go back to the pre-upgrade snapshot, which holds the old saved objects:" >&2
    echo "    make kubectl-rollback-restore" >&2
    kc_die_detail "Refused: Kibana ${kb_migrated} has migrated the saved objects, and revision ${RB_REVISION} holds Kibana ${RB_KB_VERSION}, which cannot start on them. Keep Kibana on ${kb_migrated} (make kubectl-stack-apply KUBECTL_ES_VERSION=${RB_ES_VERSION} KUBECTL_KB_VERSION=${kb_migrated}) or use make kubectl-rollback-restore"
  fi

  # The operator's webhooks refuse a lower spec.version on Elasticsearch and on
  # Kibana unless the resource carries this annotation; it must be in the
  # manifests that are put back. kubectl applies the files one by one, so a
  # refusal half way would leave Elasticsearch rolled back and Kibana not.
  dir="$(kc_revision_dir "${RB_REVISION}")"
  missing=""
  # What counts is the version the live resources ask for now; after a failed
  # rollback that can differ from what the newest revision holds.
  live_es="$(kc_live_es_version)"
  live_kb="$(kc_live_kb_version)"
  live_es="${live_es:-${RB_CURRENT_ES_VERSION:-${RB_ES_VERSION}}}"
  live_kb="${live_kb:-${RB_CURRENT_KB_VERSION}}"
  if [[ "$(kc_version_cmp "${live_es}" "${RB_ES_VERSION}")" == "1" ]] &&
    ! manifest_allows_downgrade "${dir}/10-elasticsearch.yaml"; then
    missing="Elasticsearch"
  fi
  if [[ -n "${RB_KB_VERSION}" && -n "${live_kb}" &&
    "$(kc_version_cmp "${live_kb}" "${RB_KB_VERSION}")" == "1" ]] &&
    ! manifest_allows_downgrade "${dir}/20-kibana.yaml"; then
    missing="${missing:+${missing} and }Kibana"
  fi
  if [[ -n "${missing}" ]]; then
    kc_die_detail "Revision ${RB_REVISION} holds ${missing} without the ${DOWNGRADE_ANNOTATION} annotation (kubectl/manifests/stack/), so the operator's webhook would refuse the lower version. Apply the old version with the current manifests instead: make kubectl-stack-apply KUBECTL_ES_VERSION=${RB_ES_VERSION} KUBECTL_KB_VERSION=${RB_KB_VERSION:-${RB_ES_VERSION}}"
  fi

  pending="$(kctl -n "${STACK_NS}" get pods -l "elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}" -o json 2>/dev/null |
    jq -r '[.items[] | select([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any | not)
            | .metadata.name] | join(", ")' 2>/dev/null || true)"
  RB_SUMMARY="revision ${RB_CURRENT} (Elasticsearch ${RB_CURRENT_ES_VERSION:-?}) → revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION}); no node has started on a newer version${kb_migrated:+, saved objects last migrated by Kibana ${kb_migrated}}${pending:+; pods not ready: ${pending}}"
}

step_check() {
  kc_require_cluster
  rollback_guard
  kc_step_detail "Applying the previous manifests is safe: ${RB_SUMMARY}"
}

step_apply() {
  local after revision_dir
  kc_require_cluster
  rollback_guard
  revision_dir="$(kc_revision_dir "${RB_REVISION}")"
  log "Putting revision ${RB_REVISION} back: kubectl apply -f ${revision_dir#"${REPO_ROOT}"/}/"
  if ! KUBECTL_STACK_FROM_REVISION="${RB_REVISION}" \
    KUBECTL_STACK_DESCRIPTION="rollback to revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION})" \
    KUBECTL_STEP_DETAIL_FILE="" bash "${SCRIPT_DIR}/stack.sh" apply; then
    # kubectl applies the files one by one: some may already be back on the
    # old manifest. Say so.
    kc_die_detail "kubectl apply of revision ${RB_REVISION} failed; the stack may be half rolled back (Elasticsearch spec.version $(kc_live_es_version), Kibana spec.version $(kc_live_kb_version)). Put the old version back with the current manifests: make kubectl-stack-apply KUBECTL_ES_VERSION=${RB_ES_VERSION} KUBECTL_KB_VERSION=${RB_KB_VERSION:-${RB_ES_VERSION}}"
  fi
  after="$(kc_stack_revision)"
  if [[ -f "${KUBECTL_UPGRADE_STATE}" ]]; then
    kc_state_set "${KUBECTL_UPGRADE_STATE}" STATUS rolled-back
    kc_state_set "${KUBECTL_UPGRADE_STATE}" ROLLED_BACK_TO "${RB_REVISION}"
  fi
  kc_step_detail "kubectl apply done: the stack is at revision ${after}, a copy of revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION}, Kibana ${RB_KB_VERSION:-left out}); the operator now puts the pods back"
}

rollback_run() {
  kc_require_cluster
  if rollback_target quiet; then
    PLAN_ROLLBACK_TO="revision ${RB_REVISION} (Elasticsearch ${RB_ES_VERSION})"
  fi
  RUNNER_PLAN="$(plan_build rollback-check kubectl-rollback recover-elasticsearch recover-kibana verify-stack=verify history)"
  RUNNER_LABEL="make kubectl-rollback"
  RUNNER_FAIL_HINT="  Where it stands: make kubectl-upgrade-status
  If nodes already run the newer version, the way back is: make kubectl-rollback-restore"
  runner_start rollback "Roll ${ES_NAME} back to ${PLAN_ROLLBACK_TO}" \
    "from=${RB_CURRENT_ES_VERSION:-}" "to=${RB_ES_VERSION:-}" "command=make kubectl-rollback"
  runner_run_all
  runner_finish ok "make kubectl-rollback: ${ES_NAME} is back on Elasticsearch $(kc_live_es_version) at revision $(kc_stack_revision) in $(runner_elapsed)"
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
