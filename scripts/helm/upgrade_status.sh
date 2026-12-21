#!/usr/bin/env bash
# Where an upgrade stands (make helm-upgrade-status): the recorded plan, the
# history of release eck-stack, what the operator reports while it rolls the
# nodes, and which version every node runs. Read-only.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

helm_require_helm
if ! helm_cluster_exists; then
  warn "k3d cluster '${CLUSTER_NAME}' does not exist — run: make helm-up"
  exit 0
fi
if ! kctl get --raw /readyz >/dev/null 2>&1; then
  warn "Kubernetes API for context '${KUBECONTEXT}' is not reachable (cluster stopped?) — run: make helm-cluster"
  exit 0
fi

section() { echo -e "\n${CYAN}── $* ──${RESET}"; }
state() { helm_state_get "${HELM_UPGRADE_STATE}" "$1"; }

section "Last upgrade (generated/helm/upgrade.env)"
if [[ -f "${HELM_UPGRADE_STATE}" ]]; then
  printf '  %-14s %s → %s (%s), run %s\n' "plan" "$(state FROM_VERSION)" "$(state TO_VERSION)" "$(state UPGRADE_TYPE)" "$(state RUN_ID)"
  printf '  %-14s %s\n' "status" "$(state STATUS)"
  printf '  %-14s %s\n' "snapshot" "$(state SNAPSHOT)"
  printf '  %-14s %s → %s\n' "revisions" "$(state REVISION_FROM)" "$(state REVISION_TO)"
else
  echo "  No upgrade has been planned yet (make helm-upgrade-plan)."
fi

section "helm history ${STACK_RELEASE} -n ${STACK_NS}"
helm_stack_history 12

section "Revisions recorded as healthy (make helm-rollback returns to the newest one before the current revision)"
if [[ -s "${HELM_GOOD_REVISIONS}" ]]; then
  awk -F'\t' '{printf "  revision %-3s Elasticsearch %-8s Kibana %-8s %s\n", $1, $2, $3, $4}' "${HELM_GOOD_REVISIONS}" | tail -n 6
else
  echo "  none recorded"
fi

cr="$(kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json 2>/dev/null || echo '{}')"
section "What the operator reports for ${ES_NAME}"
printf '%s' "${cr}" | jq -r '
  if .spec == null then "  Elasticsearch resource not found"
  else
    "  spec.version \(.spec.version)   status.version \(.status.version // "-")   phase \(.status.phase // "-")   health \(.status.health // "-")   available nodes \(.status.availableNodes // 0)",
    "  conditions:",
    (.status.conditions[]? | "    \(.type)=\(.status)  \(.message // "")"),
    "  inProgressOperations.upgrade.nodes:",
    ((.status.inProgressOperations.upgrade.nodes // [])
      | if length == 0 then "    (none)"
        else .[] | "    \(.name)  \(.status)  \(.message // "")\(if .predicate then "  [\(.predicate)]" else "" end)" end)
  end'

section "Elasticsearch pods and the version each node joined with"
members="$( (ES_API_TIMEOUT=8 es GET "/_cat/nodes?format=json&h=name,version,master" 2>/dev/null || true) |
  jq -c 'if type == "array" then map({key: .name, value: .}) | from_entries else {} end' 2>/dev/null || echo '{}')"
kctl -n "${STACK_NS}" get pods -l "elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}" -o json 2>/dev/null |
  jq -r --argjson m "${members:-{\}}" '
    ["POD", "READY", "POD-VERSION", "JOINED-AS", "MASTER", "STATE"],
    (.items | sort_by(.metadata.name)[] | . as $p
      | [ .metadata.name,
          (if ([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any) then "yes" else "no" end),
          (.metadata.labels["elasticsearch.k8s.elastic.co/version"] // "-"),
          ($m[.metadata.name].version // "not in cluster"),
          ($m[.metadata.name].master // "-"),
          (if .metadata.deletionTimestamp != null then "Terminating"
           else ([(.status.initContainerStatuses // [])[], (.status.containerStatuses // [])[] | .state.waiting.reason // empty]
                 | unique | join("/") | if . == "" then $p.status.phase else . end) end) ])
    | @tsv' 2>/dev/null | column -t -s "$(printf '\t')" | sed 's/^/  /' || true

section "Kibana ${KB_NAME}"
kctl -n "${STACK_NS}" get kibana "${KB_NAME}" -o json 2>/dev/null | jq -r '
  "  spec.version \(.spec.version)   status.version \(.status.version // "-")   health \(.status.health // "-")   association \(.status.associationStatus // "-")"' 2>/dev/null ||
  echo "  Kibana resource not found (left out of the release?)"
kctl -n "${STACK_NS}" get pods -l "kibana.k8s.elastic.co/name=${KB_NAME}" 2>/dev/null | sed 's/^/  /' || true

section "Where it stands"
release_version="$(helm_release_value "${STACK_RELEASE}" "${STACK_NS}" '."eck-elasticsearch".version')"
release_status="$(helm_release_json "${STACK_RELEASE}" "${STACK_NS}" | jq -r '.info.status // "not installed"' 2>/dev/null || echo "unknown")"
joined="$(printf '%s' "${members}" | jq -r 'length')"
on_target="$(printf '%s' "${members}" | jq -r --arg v "${release_version}" '[.[] | select(.version == $v)] | length')"
stuck="$(kctl -n "${STACK_NS}" get pods -l "common.k8s.elastic.co/type in (elasticsearch,kibana)" -o json 2>/dev/null |
  jq -r '[.items[] | . as $p
          | ([(.status.initContainerStatuses // [])[], (.status.containerStatuses // [])[] | .state.waiting.reason // empty]
             | map(select(test("ErrImagePull|ImagePullBackOff|CrashLoopBackOff|InvalidImageName"))) | first) as $r
          | select($r != null) | "\($p.metadata.name) (\($r))"] | join(", ")' 2>/dev/null || true)"
echo "  Release ${STACK_RELEASE}: revision $(helm_stack_revision) (${release_status}) asks for Elasticsearch ${release_version:-?}."
echo "  ${on_target} of ${joined} nodes in the cluster run ${release_version:-?}."
if [[ -n "${stuck}" ]]; then
  echo -e "  ${RED}Stuck:${RESET} ${stuck} cannot start. make helm-rollback-check says whether a Helm rollback is possible."
elif [[ "${joined}" == "$((ES_MASTER_COUNT + ES_DATA_COUNT))" && "${on_target}" == "${joined}" ]] &&
  printf '%s' "${cr}" | jq -e '.status.phase == "Ready" and .status.health == "green"' >/dev/null 2>&1; then
  echo -e "  ${GREEN}Elasticsearch ready:${RESET} every node runs ${release_version} and Elasticsearch health is green. See the Kibana section for its rollout status."
else
  echo -e "  ${YELLOW}In progress:${RESET} the operator is still working (make helm-stack-wait-es follows it node by node)."
fi
echo ""
