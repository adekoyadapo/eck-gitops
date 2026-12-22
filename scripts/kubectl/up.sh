#!/usr/bin/env bash
# make kubectl-up: bring the whole kubectl path up, from no cluster to a working stack,
# and print the access table. Every stage is idempotent, so this can be rerun
# against a live cluster. Emits one `bootstrap` run of flow `kubectl` to
# generated/flow/events.jsonl (docs/flow/CONTRACT.md).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/kubectl/lib.sh disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

# The plan below is built with jq and the version catalog (python3) before the
# preflight step has had a chance to ask for them.
for tool in jq python3; do
  command -v "${tool}" >/dev/null 2>&1 ||
    die "Required tool not found: ${tool} — install it, then run: make kubectl-preflight"
done

ES_VERSION="$(kc_desired_es_version)"
KB_VERSION="$(kc_desired_kb_version)"

# The plan: every step the run performs, in order. `target` in `run` is the
# make target that reruns the step on its own.
PLAN_FULL="$(jq -nc \
  --arg cluster "${CLUSTER_NAME}" \
  --arg ingress_version "${KUBECTL_INGRESS_NGINX_VERSION}" \
  --arg eck_version "${KUBECTL_ECK_VERSION}" \
  --arg es_version "${ES_VERSION}" \
  --arg kb_version "${KB_VERSION}" \
  '[
    {id: "preflight", title: "Check tools, Docker and host ports", actor: "make",
     run: "kubectl-preflight", script: "preflight.sh",
     explain: "Checks the required tools, Docker memory and that neither the GitOps nor the Helm cluster is holding host ports 80/443. Writes generated/kubectl/runtime.env."},
    {id: "cluster", title: "Create k3d cluster \($cluster)", actor: "make", target: $cluster,
     run: "kubectl-cluster", script: "cluster.sh",
     explain: "Creates a k3d cluster with one server and three agents, traefik disabled and host ports 80/443 on the load balancer. The kube context k3d-\($cluster) is added without becoming the current context."},
    {id: "ingress", title: "kubectl apply ingress-nginx \($ingress_version)", actor: "kubectl", target: "ingress-nginx",
     run: "kubectl-ingress", script: "ingress.sh",
     explain: "Downloads the static manifest the ingress-nginx project publishes for controller \($ingress_version) and applies it with kubectl apply -f. Every hostname of the stack is served through this controller."},
    {id: "operator", title: "kubectl apply ECK operator \($eck_version)", actor: "kubectl", target: "elastic-operator",
     run: "kubectl-operator", script: "operator.sh",
     explain: "Downloads the two manifests Elastic publishes for ECK \($eck_version) and applies them: crds.yaml (the Elasticsearch and Kibana resource types, server-side because of their size) and operator.yaml (the operator and its validating webhook, in elastic-system)."},
    {id: "minio", title: "kubectl apply MinIO snapshot store", actor: "kubectl", target: "minio",
     run: "kubectl-minio", script: "minio.sh",
     explain: "Applies kubectl/manifests/minio/: HTTPS with a demo CA, a PVC and the eck-snapshots bucket. Credentials and the certificate are piped in as Secrets, not written to files. Elasticsearch stores its snapshots here."},
    {id: "kubectl-apply", title: "kubectl apply Elasticsearch \($es_version) and Kibana", actor: "kubectl", target: "es01",
     run: "kubectl-stack-apply", script: "stack.sh", args: ["apply"],
     explain: "Fills \($es_version) into kubectl/manifests/stack/ and runs kubectl apply -f on the directory: the Elasticsearch and Kibana resources and their Ingresses. The operator does the rest. The applied files are saved as revision 1 under generated/kubectl/applied/, because kubectl itself keeps no history."},
    {id: "roll-elasticsearch", title: "Start Elasticsearch es01 (3 master + 3 data)", actor: "eck-operator", target: "es01",
     run: "kubectl-stack-wait-es", script: "stack.sh", args: ["wait-es"],
     explain: "The operator creates one StatefulSet per nodeSet and starts three master-only and three data nodes. The step ends when es01 is green on \($es_version) and answers through ingress."},
    {id: "roll-kibana", title: "Start Kibana kb01", actor: "eck-operator", target: "kb01",
     run: "kubectl-stack-wait-kb", script: "stack.sh", args: ["wait-kb"],
     explain: "The operator starts Kibana \($kb_version) once Elasticsearch is reachable and wires it to es01. The step ends when Kibana reports available through ingress."},
    {id: "seed", title: "Seed index templates and demo indices", actor: "elasticsearch", target: "es01",
     run: "kubectl-seed", script: "seed.sh",
     explain: "Creates the ILM policies, index templates, the orders write index and the logs data stream that the demo workload uses, with Elasticsearch API calls through ingress."},
    {id: "app-build", title: "Build the search-demo image", actor: "make", target: "search-demo",
     run: "kubectl-app-build", script: "app_build.sh",
     explain: "Builds the search-demo image from app/ and imports it into the k3d nodes, so the cluster needs no registry."},
    {id: "app-start", title: "kubectl apply search-demo", actor: "kubectl", target: "search-demo",
     run: "kubectl-app", script: "app.sh",
     explain: "Applies kubectl/manifests/search-demo/. The app indexes and searches orders and logs continuously, which is what shows whether an upgrade disturbs traffic."},
    {id: "snapshot-repo", title: "Register snapshot repository and SLM", actor: "elasticsearch", target: "es01",
     run: "kubectl-snapshot-setup", script: "snapshot.sh", args: ["setup"],
     explain: "Registers the MinIO bucket as S3 repository minio-s3, has every node verify it, and creates the daily snapshot lifecycle policy."},
    {id: "snapshot", title: "Take baseline snapshot", actor: "elasticsearch", target: "es01",
     run: "kubectl-snapshot-baseline", script: "snapshot.sh", args: ["baseline"],
     explain: "Takes a snapshot of the demo indices, Kibana and the cluster state on \($es_version) and waits for SUCCESS. This is the restore point for later rollbacks."},
    {id: "verify", title: "Verify the stack through ingress", actor: "make",
     run: "kubectl-verify", script: "verify.sh",
     explain: "Checks the five components, the Elasticsearch version and node roles, Kibana, the app and the latest snapshot, all through the ingress hostnames."},
    {id: "access", title: "Print URLs and credentials", actor: "make",
     run: "kubectl-creds", script: "access.sh",
     explain: "Prints every ingress URL with its credentials and saves the table to generated/kubectl/access.txt."}
  ]')"
PLAN="$(printf '%s' "${PLAN_FULL}" | jq -c '[.[] | del(.run, .script, .args) | with_entries(select(.value != null))]')"

KUBECTL_STEP_DETAIL_FILE="$(mktemp -t kubectl-step-detail.XXXXXX)"
export KUBECTL_STEP_DETAIL_FILE

RUN_STARTED="$(date +%s)"
CURRENT_STEP=""
RUN_OPEN=0

step_field() {
  printf '%s' "${PLAN_FULL}" | jq -r --arg id "$1" --arg f "$2" '.[] | select(.id == $id) | .[$f] // empty'
}

# Mark every step after <id> as skipped, so a failed run still accounts for its whole plan.
skip_after() {
  local failed="$1" id seen=0
  while IFS= read -r id; do
    if [[ "${seen}" -eq 1 ]]; then
      flow_step_end "${id}" skipped "detail=not run: step ${failed} failed"
    fi
    if [[ "${id}" == "${failed}" ]]; then
      seen=1
    fi
  done < <(printf '%s' "${PLAN_FULL}" | jq -r '.[].id')
}

finish() {
  local rc=$?
  rm -f "${KUBECTL_STEP_DETAIL_FILE}"
  if [[ "${RUN_OPEN}" -eq 1 ]]; then
    if [[ -n "${CURRENT_STEP}" ]]; then
      flow_step_end "${CURRENT_STEP}" failed "detail=interrupted (exit code ${rc})"
      skip_after "${CURRENT_STEP}"
    fi
    flow_run_end failed "detail=make kubectl-up stopped at step ${CURRENT_STEP:-none} (exit code ${rc})"
  fi
  exit "${rc}"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_step() {
  local id="$1" title actor target run script started rc=0 detail elapsed
  local args=()
  title="$(step_field "${id}" title)"
  actor="$(step_field "${id}" actor)"
  target="$(step_field "${id}" target)"
  run="$(step_field "${id}" run)"
  script="$(step_field "${id}" script)"
  while IFS= read -r arg; do
    [[ -n "${arg}" ]] && args+=("${arg}")
  done < <(printf '%s' "${PLAN_FULL}" | jq -r --arg id "${id}" '.[] | select(.id == $id) | .args // [] | .[]')

  echo ""
  echo -e "${CYAN}━━ ${title}  (make ${run}) ━━${RESET}"
  CURRENT_STEP="${id}"
  : >"${KUBECTL_STEP_DETAIL_FILE}"
  flow_step_start "${id}" "${title}" "actor=${actor}" "target=${target}" "command=make ${run}"
  started="$(date +%s)"
  bash "${SCRIPT_DIR}/${script}" ${args[@]+"${args[@]}"} || rc=$?
  elapsed="$(kc_fmt_duration $(($(date +%s) - started)))"
  detail="$(tail -n 1 "${KUBECTL_STEP_DETAIL_FILE}" 2>/dev/null || true)"

  if [[ "${rc}" -eq 0 ]]; then
    flow_step_end "${id}" ok "detail=${detail:-done} (${elapsed})"
    CURRENT_STEP=""
    return 0
  fi
  flow_step_end "${id}" failed "detail=${detail:-make ${run} failed} (exit code ${rc}, ${elapsed})"
  skip_after "${id}"
  flow_run_end failed "detail=make kubectl-up failed at step ${id}: rerun with 'make ${run}' after fixing it, then 'make kubectl-up'"
  RUN_OPEN=0
  CURRENT_STEP=""
  echo -e "${RED}[$(date +%H:%M:%S)] ✗${RESET} Step '${id}' failed (exit code ${rc}). Fix it and rerun 'make ${run}' or 'make kubectl-up'." >&2
  exit "${rc}"
}

log "kubectl path bootstrap: Elasticsearch ${ES_VERSION}, Kibana ${KB_VERSION}, cluster ${CLUSTER_NAME} (context ${KUBECONTEXT})"
flow_run_start kubectl bootstrap "Bootstrap kubectl path: Elasticsearch ${ES_VERSION}" \
  "to=${ES_VERSION}" "plan=${PLAN}" "command=make kubectl-up" actor=engineer
RUN_OPEN=1

# Read the ids first: the stages must not inherit the plan as their stdin.
STEP_IDS=()
while IFS= read -r step_id; do
  STEP_IDS+=("${step_id}")
done < <(printf '%s' "${PLAN_FULL}" | jq -r '.[].id')
for step_id in "${STEP_IDS[@]}"; do
  run_step "${step_id}"
done

total="$(kc_fmt_duration $(($(date +%s) - RUN_STARTED)))"
flow_run_end ok "detail=kubectl path is up: Elasticsearch ${ES_VERSION} (3 master + 3 data), Kibana ${KB_VERSION}, in ${total}"
RUN_OPEN=0
echo ""
ok "make kubectl-up finished in ${total} — cluster ${CLUSTER_NAME} is running (tear down with: make kubectl-teardown)"
