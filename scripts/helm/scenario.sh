#!/usr/bin/env bash
# Upgrade scenarios on the Helm path. Each one runs start to finish as a single
# run (kind=scenario) made of the same steps as the upgrade and rollback
# targets, and leaves the cluster healthy.
#
#   scenario.sh run app-stopped       stop the app, snapshot, upgrade, verify, start the app
#   scenario.sh run live-traffic      upgrade under traffic; fail above APP_MAX_FAIL_PCT
#   scenario.sh run bad-tag           upgrade to an image that does not exist; helm rollback
#   scenario.sh run restore-rollback  a completed upgrade is declared broken; helm rollback
#                                     refuses; recover by reinstall and snapshot restore
#   scenario.sh run kibana-fail       break Kibana only, through Helm values; helm rollback
#   scenario.sh step <name>           one of the scenario's own steps, by hand
#
# Versions: Elasticsearch only moves forward. app-stopped, live-traffic and
# restore-rollback need a real upgrade and take the next version after the one
# the cluster runs (TARGET_VERSION overrides); restore-rollback ends on the
# version it started from. bad-tag uses the next version when there is one and
# otherwise the current version with a tag that does not exist; kibana-fail
# changes no version. When the catalog has nothing newer, the first three say so
# and stop; make helm-teardown FORCE=1 && make helm-up resets to the baseline.
#
# Settings:
#   TARGET_VERSION     version for the scenarios that upgrade
#   SCENARIO_TRAFFIC   traffic mode during live-traffic, bad-tag and kibana-fail (default peak)
#   APP_MAX_FAIL_PCT   highest app error rate live-traffic accepts, in percent (default 1)
#   BAD_ES_IMAGE       image for bad-tag (default <repository>:<target>-does-not-exist)
#   KIBANA_BREAK       config (default) | image
# shellcheck disable=SC2034  # RUNNER_* and PLAN_* are read by runner.sh and plans.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/helm/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=scripts/helm/runner.sh disable=SC1091
source "${SCRIPT_DIR}/runner.sh"
# shellcheck source=scripts/helm/plans.sh disable=SC1091
source "${SCRIPT_DIR}/plans.sh"

ES_NODE_COUNT=$((ES_MASTER_COUNT + ES_DATA_COUNT))
ES_IMAGE_REPO="docker.elastic.co/elasticsearch/elasticsearch"
KB_IMAGE_REPO="docker.elastic.co/kibana/kibana"
SCENARIO_TRAFFIC="${SCENARIO_TRAFFIC:-peak}"
KIBANA_BROKEN_VALUES="${HELM_GEN_VALUES_DIR}/kibana-broken.yaml"
ES_POD_SELECTOR="elasticsearch.k8s.elastic.co/cluster-name=${ES_NAME}"
KB_POD_SELECTOR="kibana.k8s.elastic.co/name=${KB_NAME}"

SCENARIO_CURRENT=""
SCENARIO_NEXT=""

# ── Helpers ──────────────────────────────────────────────────────────────────

es_pod_uids() {
  kctl -n "${STACK_NS}" get pods -l "${ES_POD_SELECTOR}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.uid}{"\n"}{end}' 2>/dev/null | sort
}

# pods_not_ready <selector>: "name (reason)" of every pod that is not ready.
pods_not_ready() {
  kctl -n "${STACK_NS}" get pods -l "$1" -o json 2>/dev/null |
    jq -r '[.items[]
      | select([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any | not)
      | "\(.metadata.name) (\([(.status.initContainerStatuses // [])[], (.status.containerStatuses // [])[]
            | .state.waiting.reason // empty] | unique | join("/") | if . == "" then "not ready" else . end))"]
      | join(", ")' 2>/dev/null || true
}

kb_ready_pods() {
  kctl -n "${STACK_NS}" get pods -l "${KB_POD_SELECTOR}" -o json 2>/dev/null |
    jq -r '[.items[] | select([.status.conditions[]? | select(.type == "Ready") | .status == "True"] | any)
            | .metadata.name] | join(", ")' 2>/dev/null || true
}

# app_window <label>: save the app counters and print the error rate since `pre`.
app_window() {
  local label="$1" report
  if [[ "$(helm_app_replicas)" == "0" ]]; then
    echo "app stopped"
    return 0
  fi
  bash "${SCRIPT_DIR}/app.sh" stats "${label}" >&2
  HELM_STEP_DETAIL_FILE="" bash "${SCRIPT_DIR}/app.sh" report pre "${label}" >&2 || true
  report="$(helm_run_dir)/app-report-pre-to-${label}.json"
  if [[ -s "${report}" ]]; then
    jq -r '"app: \(.window.failed) failed and \(.window.retried_ok) retried of \(.window.operations) operations (\(.window.fail_pct)%)"' "${report}"
  else
    echo "app: counters not available"
  fi
}

# scenario_versions: set SCENARIO_CURRENT and SCENARIO_NEXT ("" when none).
scenario_versions() {
  local versions
  versions="$(helm_es_versions)"
  [[ -n "${versions}" ]] || die "Elasticsearch is not reachable at ${ES_URL} — see: make helm-status"
  [[ "$(printf '%s\n' "${versions}" | grep -c .)" == "1" ]] ||
    die "The nodes run more than one version ($(printf '%s' "${versions}" | tr '\n' ' ')) — see: make helm-upgrade-status"
  SCENARIO_CURRENT="${versions}"
  SCENARIO_NEXT="${TARGET_VERSION:-}"
  if [[ -z "${SCENARIO_NEXT}" ]]; then
    SCENARIO_NEXT="$(catalog_default_target "${SCENARIO_CURRENT}" upgrade 2>/dev/null || true)"
  fi
}

# Stop plainly when a scenario needs a real upgrade and there is none left.
require_next_version() {
  local name="$1"
  if [[ -z "${SCENARIO_NEXT}" ]]; then
    echo -e "${RED}No further version is available.${RESET}" >&2
    echo "  The cluster runs ${SCENARIO_CURRENT} and config/versions.yaml has nothing newer to upgrade to." >&2
    echo "  Scenario ${name} needs a real upgrade, and Elasticsearch only moves forward." >&2
    echo "  Reset to the baseline ($(catalog_baseline)) with: make helm-teardown FORCE=1 && make helm-up   (about four minutes)" >&2
    exit 1
  fi
}

scenario_start() {
  local name="$1" title="$2" from="$3" to="$4"
  RUNNER_LABEL="make helm-scenario-${name}"
  RUNNER_FAIL_HINT="  The scenario stopped before it finished. Where things stand: make helm-upgrade-status
  Back to the last good revision: make helm-rollback (or make helm-rollback-restore once nodes have upgraded)
  The app: make helm-app-start, make helm-traffic-peak"
  runner_start scenario "${title}" "scenario=${name}" "from=${from}" "to=${to}" "command=make helm-scenario-${name}"
}

# ── Scenario steps ───────────────────────────────────────────────────────────

step_healthy() {
  local health kb_status version
  helm_require_cluster
  helm_stack_healthy || helm_die_detail "The stack is not healthy to begin with — see: make helm-status"
  health="$(es GET "/_cluster/health" 2>/dev/null | jq -r '"\(.status) \(.number_of_nodes)"' 2>/dev/null || true)"
  [[ "${health}" == "green ${ES_NODE_COUNT}" ]] ||
    helm_die_detail "Cluster health is '${health:-unknown}', expected 'green ${ES_NODE_COUNT}'"
  kb_status="$(kb GET "/api/status" 2>/dev/null | jq -r '.status.overall.level // empty' 2>/dev/null || true)"
  [[ "${kb_status}" == "available" ]] || helm_die_detail "Kibana is '${kb_status:-unreachable}', expected available"
  version="$(helm_es_versions | tr '\n' ' ' | sed 's/ $//')"
  es_pod_uids >"$(helm_run_dir)/es-pods-before.tsv"
  kb_ready_pods >"$(helm_run_dir)/kb-pods-before.txt"
  helm_es_nodes_table >"$(helm_run_dir)/nodes-before.txt" 2>/dev/null || true
  if [[ "$(helm_app_replicas)" != "0" ]]; then
    bash "${SCRIPT_DIR}/app.sh" stats pre
  fi
  helm_step_detail "Healthy before the change: ${ES_NAME} green with ${ES_NODE_COUNT} nodes on ${version}, Kibana available (pod $(cat "$(helm_run_dir)/kb-pods-before.txt")), ${STACK_RELEASE} revision $(helm_stack_revision)"
}

step_break_kibana() {
  local mode="${KIBANA_BREAK:-config}" version rev_before what
  helm_require_cluster
  version="$(helm_desired_kb_version)"
  rev_before="$(helm_stack_revision)"
  helm_gen_dirs
  case "${mode}" in
    config)
      what="a Kibana setting that does not exist (scenario.broken_setting)"
      cat >"${KIBANA_BROKEN_VALUES}" <<'EOF'
# Written by make helm-scenario-kibana-fail: a setting Kibana does not know.
# Kibana refuses to start with an unknown setting, so the new pod crash-loops.
eck-kibana:
  config:
    scenario.broken_setting: true
EOF
      ;;
    image)
      what="a Kibana image that does not exist (${KB_IMAGE_REPO}:${version}-does-not-exist)"
      cat >"${KIBANA_BROKEN_VALUES}" <<EOF
# Written by make helm-scenario-kibana-fail: an image tag that does not exist.
eck-kibana:
  image: ${KB_IMAGE_REPO}:${version}-does-not-exist
EOF
      ;;
    *) die "KIBANA_BREAK must be config or image, not '${mode}'" ;;
  esac
  log "Injecting the fault through Helm values: ${KIBANA_BROKEN_VALUES#"${REPO_ROOT}"/}"
  sed 's/^/    /' "${KIBANA_BROKEN_VALUES}"
  HELM_STACK_EXTRA_VALUES="${KIBANA_BROKEN_VALUES}" bash "${SCRIPT_DIR}/stack.sh" apply
  helm_step_detail "helm upgrade returned without error: ${STACK_RELEASE} revision ${rev_before} → $(helm_stack_revision) with ${what}; the Elasticsearch values are unchanged"
}

step_es_unaffected() {
  local failures=0 health version before now kb_status kb_pods broken app
  helm_require_cluster
  fail() {
    echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} $*" >&2
    failures=$((failures + 1))
  }
  health="$(es GET "/_cluster/health" 2>/dev/null | jq -r '"\(.status) \(.number_of_nodes)"' 2>/dev/null || true)"
  if [[ "${health}" == "green ${ES_NODE_COUNT}" ]]; then
    ok "cluster health green with ${ES_NODE_COUNT} nodes"
  else
    fail "cluster health is '${health:-unknown}', expected 'green ${ES_NODE_COUNT}'"
  fi
  version="$(helm_es_versions | tr '\n' ' ' | sed 's/ $//')"
  before="$(cat "$(helm_run_dir)/es-pods-before.tsv" 2>/dev/null || true)"
  now="$(es_pod_uids)"
  if [[ -n "${before}" && "${before}" == "${now}" ]]; then
    ok "the same ${ES_NODE_COUNT} Elasticsearch pods are running as before the change (no pod was replaced)"
  else
    fail "the Elasticsearch pods changed since the scenario started"
  fi
  if kctl -n "${STACK_NS}" get elasticsearch "${ES_NAME}" -o json 2>/dev/null |
    jq -e '.status.phase == "Ready" and (.status.inProgressOperations.upgrade.nodes // [] | length) == 0' >/dev/null 2>&1; then
    ok "the operator reports ${ES_NAME} Ready with no upgrade in progress"
  else
    fail "the operator does not report ${ES_NAME} Ready"
  fi
  kb_status="$(kb GET "/api/status" 2>/dev/null | jq -r '"\(.status.overall.level) on \(.version.number)"' 2>/dev/null || true)"
  kb_pods="$(kb_ready_pods)"
  broken="$(pods_not_ready "${KB_POD_SELECTOR}")"
  log "Kibana through ingress: ${kb_status:-unreachable}; ready pod(s): ${kb_pods:-none}; not ready: ${broken:-none}"
  app="$(app_window during)"
  if [[ "${failures}" -gt 0 ]]; then
    helm_die_detail "Elasticsearch was affected by the Kibana change: ${failures} check(s) did not pass"
  fi
  helm_step_detail "Elasticsearch unaffected: green, ${ES_NODE_COUNT} nodes on ${version}, no Elasticsearch pod replaced; Kibana through ingress: ${kb_status:-unreachable} (ready pod: ${kb_pods:-none}; broken pod: ${broken:-none}); ${app}"
}

step_serving() {
  local failures=0 from root health members newer hits doc stuck app smoke="helm-scenario-smoke"
  helm_require_cluster
  from="$(helm_state_get "${HELM_UPGRADE_STATE}" FROM_VERSION)"
  fail() {
    echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} $*" >&2
    failures=$((failures + 1))
  }
  root="$(es GET "/" 2>/dev/null | jq -r '.version.number // empty' 2>/dev/null || true)"
  if [[ -n "${root}" ]]; then
    ok "Elasticsearch answers through ingress (node on ${root})"
  else
    fail "Elasticsearch does not answer through ingress"
  fi
  health="$(es GET "/_cluster/health" 2>/dev/null | jq -r '"\(.status), \(.number_of_nodes) of '"${ES_NODE_COUNT}"' nodes, \(.unassigned_shards) unassigned shards"' 2>/dev/null || true)"
  case "${health}" in
    green* | yellow*) ok "cluster health ${health}: every primary shard is available" ;;
    *) fail "cluster health is '${health:-unknown}'" ;;
  esac
  members="$(helm_es_nodes)"
  printf '%s\n' "${members}" | sed 's/^/    /'
  newer="$(printf '%s\n' "${members}" | awk -v v="${from}" '$2 != v' | grep -c . || true)"
  if [[ "${newer}" == "0" && -n "${members}" ]]; then
    ok "every node in the cluster still runs ${from}"
  else
    fail "${newer} node(s) in the cluster do not run ${from}"
  fi
  hits="$(es GET "/${APP_ORDERS_ALIAS}/_search?size=1&track_total_hits=true" 2>/dev/null | jq -r '.hits.total.value // 0' 2>/dev/null || echo 0)"
  doc="$(jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{"@timestamp": $ts, note: "bad-tag scenario smoke test"}')"
  es DELETE "/${smoke}" >/dev/null 2>&1 || true
  if [[ "${hits}" -gt 0 ]] &&
    es PUT "/${smoke}/_doc/1?refresh=true" "${doc}" 2>/dev/null | jq -e '.result == "created"' >/dev/null 2>&1; then
    ok "search on ${APP_ORDERS_ALIAS} returns ${hits} hits and a test document was indexed"
  else
    fail "search or indexing does not work (orders hits ${hits})"
  fi
  es DELETE "/${smoke}" >/dev/null 2>&1 || true
  stuck="$(pods_not_ready "${ES_POD_SELECTOR}")"
  log "Pods that cannot start: ${stuck:-none}"
  app="$(app_window during)"
  if [[ "${failures}" -gt 0 ]]; then
    helm_die_detail "The cluster is not serving on ${from}: ${failures} check(s) did not pass"
  fi
  helm_step_detail "Still serving on ${from}: health ${health}; search and indexing work; stuck: ${stuck:-none}; ${app}"
}

step_declare_broken() {
  local from to
  helm_require_cluster
  from="$(helm_state_get "${HELM_UPGRADE_STATE}" FROM_VERSION)"
  to="$(helm_state_get "${HELM_UPGRADE_STATE}" TO_VERSION)"
  [[ -n "${from}" && -n "${to}" ]] || die "No upgrade recorded in generated/helm/upgrade.env"
  helm_es_nodes_table
  helm_state_set "${HELM_UPGRADE_STATE}" STATUS declared-broken
  helm_step_detail "Upgrade ${from} → ${to} declared broken after all ${ES_NODE_COUNT} nodes moved to ${to}; it has to be undone"
}

# ── The scenarios ────────────────────────────────────────────────────────────

scenario_app_stopped() {
  scenario_versions
  require_next_version app-stopped
  PLAN_FROM="${SCENARIO_CURRENT}"
  PLAN_TO="${SCENARIO_NEXT}"
  plan_app_state
  export UPGRADE_MODE=upgrade TARGET_VERSION="${SCENARIO_NEXT}"
  RUNNER_PLAN="$(plan_build resolve images preflight app-stop snapshot helm-upgrade roll-elasticsearch roll-kibana verify app-start history)"
  scenario_start app-stopped "Scenario: upgrade ${PLAN_FROM} → ${PLAN_TO} with the app stopped" "${PLAN_FROM}" "${PLAN_TO}"
  runner_run_all
  runner_finish ok "Scenario app-stopped: upgraded ${PLAN_FROM} → ${PLAN_TO} with the app stopped; document counts unchanged across the upgrade; app started again ($(runner_elapsed))"
}

scenario_live_traffic() {
  local keys=() report summary
  scenario_versions
  require_next_version live-traffic
  PLAN_FROM="${SCENARIO_CURRENT}"
  PLAN_TO="${SCENARIO_NEXT}"
  plan_app_state
  [[ "${PLAN_APP_REPLICAS}" != "0" ]] || die "search-demo is stopped — start it first: make helm-app-start"
  PLAN_APP_MODE="${SCENARIO_TRAFFIC}"
  export UPGRADE_MODE=upgrade TARGET_VERSION="${SCENARIO_NEXT}"
  keys=(resolve images preflight traffic snapshot helm-upgrade roll-elasticsearch roll-kibana verify traffic-report)
  if [[ "${PLAN_APP_MODE}" != "${PLAN_APP_MODE_AFTER}" ]]; then
    keys+=(traffic-restore)
  fi
  keys+=(history)
  RUNNER_PLAN="$(plan_build "${keys[@]}")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" traffic-report "$(jq -nc --arg max "${APP_MAX_FAIL_PCT:-1}" '{
    title: "Report the app error rate (limit \($max)%)", env: {APP_ENFORCE_FAIL_PCT: "1"},
    explain: "Compares the app counters from before the upgrade with now. The scenario fails if more than \($max)% of the operations sent during the upgrade failed (APP_MAX_FAIL_PCT)."}')")"
  scenario_start live-traffic "Scenario: upgrade ${PLAN_FROM} → ${PLAN_TO} under live traffic (${PLAN_APP_MODE})" "${PLAN_FROM}" "${PLAN_TO}"
  runner_run_all
  report="${RUNNER_RUN_DIR}/app-report-pre-to-post.json"
  summary="$(jq -r '"error rate before \(.before.fail_pct)%, during the upgrade \(.window.fail_pct)% (\(.window.failed) failed, \(.window.retried_ok) retried, of \(.window.operations))"' "${report}" 2>/dev/null || echo "error rate not measured")"
  runner_finish ok "Scenario live-traffic: upgraded ${PLAN_FROM} → ${PLAN_TO} under ${PLAN_APP_MODE} traffic; ${summary}; limit ${APP_MAX_FAIL_PCT:-1}% ($(runner_elapsed))"
}

scenario_bad_tag() {
  local image keys=()
  scenario_versions
  PLAN_FROM="${SCENARIO_CURRENT}"
  PLAN_TO="${SCENARIO_NEXT:-${SCENARIO_CURRENT}}"
  if [[ -z "${SCENARIO_NEXT}" ]]; then
    warn "No further version after ${SCENARIO_CURRENT} in config/versions.yaml: the scenario keeps the version and only breaks the image tag"
  fi
  image="${BAD_ES_IMAGE:-${ES_IMAGE_REPO}:${PLAN_TO}-does-not-exist}"
  plan_app_state
  PLAN_APP_MODE="${SCENARIO_TRAFFIC}"
  PLAN_ROLLBACK_TO="the revision that was healthy before (Elasticsearch ${PLAN_FROM})"
  export UPGRADE_MODE=upgrade TARGET_VERSION="${PLAN_TO}" UPGRADE_ES_IMAGE="${image}" UPGRADE_ALLOW_SAME_VERSION=1

  keys=(resolve images preflight)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    keys+=(traffic)
  fi
  keys+=(snapshot helm-upgrade roll-elasticsearch scenario-serving=verify-serving
    rollback-check helm-rollback recover-elasticsearch recover-kibana verify-stack=verify)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    keys+=(traffic-report)
    if [[ "${PLAN_APP_MODE}" != "${PLAN_APP_MODE_AFTER}" ]]; then
      keys+=(traffic-restore)
    fi
  fi
  keys+=(history)
  RUNNER_PLAN="$(plan_build "${keys[@]}")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" images "$(jq -nc --arg image "${image}" '{
    expect: "failed", title: "Image check finds the missing tag",
    explain: "The registry has no image \($image). A normal upgrade stops here, before anything changes. The scenario goes on regardless, to show what the cluster does when such a tag gets through."}')")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" helm-upgrade "$(jq -nc --arg image "${image}" '{
    title: "helm upgrade eck-stack with an image that does not exist",
    explain: "Injects the fault: helm upgrade with eck-elasticsearch.image=\($image). Helm reports success, because it only stores the manifest; whether the nodes can start is up to the operator."}')")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" roll-elasticsearch "$(jq -nc --arg from "${PLAN_FROM}" '{
    expect: "failed", title: "Operator starts the roll; the first node cannot start",
    explain: "The operator deletes the first pod and creates its replacement with the new image, which cannot be pulled. It does not touch a second node while one is missing, so the rest of the cluster keeps running \($from). The step detects the stuck pod and fails."}')")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" snapshot '{explain: "Records the document counts and takes a snapshot, as every upgrade does before it changes anything."}')"

  scenario_start bad-tag "Scenario: upgrade ${PLAN_FROM} → ${PLAN_TO} with an image tag that does not exist" "${PLAN_FROM}" "${PLAN_TO}"
  runner_run_all
  runner_finish rolled-back "Scenario bad-tag: the missing image ${image#docker.elastic.co/} stopped the roll at the first node, the cluster kept serving on ${PLAN_FROM}, and helm rollback brought it back to green on ${PLAN_FROM} ($(runner_elapsed))"
}

scenario_restore_rollback() {
  scenario_versions
  require_next_version restore-rollback
  PLAN_FROM="${SCENARIO_CURRENT}"
  PLAN_TO="${SCENARIO_NEXT}"
  PLAN_RESTORE_VERSION="${SCENARIO_CURRENT}"
  PLAN_SNAPSHOT="the snapshot taken before the upgrade"
  PLAN_ROLLBACK_TO="the revision that held Elasticsearch ${PLAN_FROM}"
  plan_app_state
  export UPGRADE_MODE=upgrade TARGET_VERSION="${SCENARIO_NEXT}"
  # The restore is for the upgrade this scenario runs, whatever the caller's environment says.
  unset RESTORE_VERSION SNAPSHOT_NAME

  RUNNER_PLAN="$(plan_build resolve images preflight app-stop snapshot helm-upgrade roll-elasticsearch roll-kibana verify \
    scenario-declare-broken=declare-broken rollback-check restore-check stack-remove stack-install start-elasticsearch \
    snapshot-repo restore verify-restore start-kibana app-start verify-stack=verify-restored access history)"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" rollback-check "$(jq -nc --arg from "${PLAN_FROM}" --arg to "${PLAN_TO}" '{
    expect: "failed", title: "helm rollback is refused",
    explain: "Tries the quick way back first. Every node has started on \($to), so the check refuses: Helm could put the \($from) manifest back, but \($from) cannot read data written by \($to)."}')")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" app-stop '{explain: "Scales search-demo to zero through its Helm release. With nothing writing, the snapshot holds exactly the documents counted before it, and the restore can be checked to the document."}')"

  scenario_start restore-rollback "Scenario: upgrade ${PLAN_FROM} → ${PLAN_TO} declared broken; back to ${PLAN_FROM} by reinstall and restore" "${PLAN_FROM}" "${PLAN_TO}"
  runner_run_all
  runner_finish rolled-back "Scenario restore-rollback: upgrade ${PLAN_FROM} → ${PLAN_TO} completed and was declared broken; helm rollback refused; the stack was reinstalled on ${PLAN_FROM} and the pre-upgrade snapshot restored with matching document counts ($(runner_elapsed))"
}

scenario_kibana_fail() {
  local keys=()
  scenario_versions
  PLAN_FROM="${SCENARIO_CURRENT}"
  PLAN_TO="${SCENARIO_CURRENT}"
  plan_app_state
  PLAN_APP_MODE="${SCENARIO_TRAFFIC}"
  PLAN_ROLLBACK_TO="the revision that was healthy before the Kibana change"

  keys=(scenario-healthy=preflight)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    keys+=(traffic)
  fi
  keys+=(scenario-break-kibana=helm-upgrade roll-kibana scenario-es-unaffected=verify-elasticsearch
    rollback-check helm-rollback recover-elasticsearch recover-kibana verify-stack=verify)
  if [[ "${PLAN_APP_REPLICAS}" != "0" ]]; then
    keys+=(traffic-report)
    if [[ "${PLAN_APP_MODE}" != "${PLAN_APP_MODE_AFTER}" ]]; then
      keys+=(traffic-restore)
    fi
  fi
  keys+=(history)
  RUNNER_PLAN="$(plan_build "${keys[@]}")"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" roll-kibana '{
    expect: "failed", title: "Operator rolls Kibana; the new pod cannot start",
    explain: "The operator creates a new Kibana pod from the changed spec. It cannot start, and the Deployment keeps the old pod until the new one is ready, so the rollout never finishes. The step detects the stuck pod and fails."}')"
  RUNNER_PLAN="$(plan_edit "${RUNNER_PLAN}" recover-elasticsearch '{
    title: "Confirm Elasticsearch needs no recovery",
    explain: "The rollback changed nothing for Elasticsearch. The step confirms the operator has nothing to do: six nodes, green, no restart."}')"

  scenario_start kibana-fail "Scenario: a Helm values change breaks Kibana only (Elasticsearch ${PLAN_FROM})" "${PLAN_FROM}" "${PLAN_TO}"
  runner_run_all
  runner_finish rolled-back "Scenario kibana-fail: the broken Kibana setting stopped Kibana's rollout, Elasticsearch stayed green on ${PLAN_FROM} with no pod replaced, and helm rollback restored Kibana ($(runner_elapsed))"
}

case "${1:-}" in
  run)
    helm_require_cluster
    case "${2:-}" in
      app-stopped) scenario_app_stopped ;;
      live-traffic) scenario_live_traffic ;;
      bad-tag) scenario_bad_tag ;;
      restore-rollback) scenario_restore_rollback ;;
      kibana-fail) scenario_kibana_fail ;;
      *) die "Usage: $0 run <app-stopped|live-traffic|bad-tag|restore-rollback|kibana-fail>" ;;
    esac
    ;;
  step)
    case "${2:-}" in
      healthy) step_healthy ;;
      break-kibana) step_break_kibana ;;
      es-unaffected) step_es_unaffected ;;
      serving) step_serving ;;
      declare-broken) step_declare_broken ;;
      *) die "Usage: $0 step <healthy|break-kibana|es-unaffected|serving|declare-broken>" ;;
    esac
    ;;
  *) die "Usage: $0 run <scenario> | step <name>" ;;
esac
