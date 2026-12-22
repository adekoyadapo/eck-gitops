#!/usr/bin/env bash
# The step catalogue of the kubectl path's lifecycle runs. Sourced after lib.sh
# and runner.sh by upgrade.sh, rollback.sh, restore.sh and scenario.sh.
#
# Every entry is one step an engineer can run by hand (`run`), implemented by
# one stage script (`script` + `args`). A run is a list of entries:
#
#   RUNNER_PLAN="$(plan_build resolve images preflight snapshot kubectl-apply …)"
#
# `key=id` uses an entry under another step id, for a run that needs the same
# action twice (a scenario that verifies before and after a rollback).
#
# The texts are filled in from these variables, set by the caller first:
#   PLAN_FROM, PLAN_TO          versions the run goes from and to
#   PLAN_TYPE                   patch | minor | major
#   PLAN_APP_MODE               traffic mode during the run
#   PLAN_APP_MODE_AFTER         traffic mode to return to afterwards
#   PLAN_ROLLBACK_TO            "revision 7 (Elasticsearch 8.19.26)"
#   PLAN_RESTORE_VERSION        version kubectl-rollback-restore reinstalls
#   PLAN_SNAPSHOT               snapshot kubectl-rollback-restore restores
# shellcheck disable=SC2034,SC2016

PLAN_FROM="${PLAN_FROM:-}"
PLAN_TO="${PLAN_TO:-}"
PLAN_TYPE="${PLAN_TYPE:-}"
PLAN_APP_MODE="${PLAN_APP_MODE:-offpeak}"
PLAN_APP_MODE_AFTER="${PLAN_APP_MODE_AFTER:-peak}"
PLAN_ROLLBACK_TO="${PLAN_ROLLBACK_TO:-the previous good revision}"
PLAN_RESTORE_VERSION="${PLAN_RESTORE_VERSION:-}"
PLAN_SNAPSHOT="${PLAN_SNAPSHOT:-the pre-upgrade snapshot}"

PLAN_CATALOG_JQ='
{
  # ── Upgrade ────────────────────────────────────────────────────────────────
  "resolve": {
    title: "Resolve and validate the target version", actor: "engineer", target: "es01",
    run: "make kubectl-upgrade-plan", script: "upgrade.sh", args: ["step", "resolve"],
    explain: "Reads the version the nodes run now, picks the target (TARGET_VERSION, or the next step in config/versions.yaml) and checks the path with scripts/version_catalog.py: no downgrade, no skipped major, a 9.x upgrade only from the latest 8.19. Nothing in the cluster changes."},
  "images": {
    title: "Confirm the \($to) images exist", actor: "make", target: "docker.elastic.co",
    run: "make kubectl-upgrade-images", script: "upgrade.sh", args: ["step", "images"],
    explain: "Asks the registry for the Elasticsearch and Kibana images of \($to). A tag that does not exist would leave the first restarted node unable to start, so it is checked before anything changes."},
  "preflight": {
    title: "Preflight: health, versions, deprecations", actor: "make", target: "es01",
    run: "make kubectl-upgrade-preflight", script: "upgrade.sh", args: ["step", "preflight"],
    explain: "Requires a green cluster with every node on \($from), Elasticsearch and Kibana resources that ask for \($from), an available Kibana, a reachable snapshot repository and data node disks below the low watermark, and reads the deprecation API. Critical deprecations stop a major upgrade."},
  "app-stop": {
    title: "Stop the app", actor: "kubectl", target: "search-demo",
    run: "make kubectl-app-stop", script: "app.sh", args: ["stop"],
    explain: "Scales the search-demo Deployment to zero with kubectl scale, so nothing writes to Elasticsearch while it changes."},
  "traffic": {
    title: (if $mode == $mode_after then "Keep live traffic (\($mode))" else "Switch traffic to \($mode)" end),
    actor: "kubectl", target: "search-demo",
    run: "make kubectl-traffic-\($mode)", script: "app.sh", args: ["traffic", $mode],
    explain: "Sets the traffic mode of search-demo to \($mode) with kubectl apply of the one ConfigMap that holds it. The app keeps indexing and searching during the upgrade, which is how the run measures what clients would see."},
  "snapshot": {
    title: "Take the pre-upgrade snapshot", actor: "elasticsearch", target: "es01",
    run: "make kubectl-upgrade-snapshot", script: "upgrade.sh", args: ["step", "snapshot"],
    explain: "Records the document count of every workload index, then snapshots the indices, Kibana and the cluster state to MinIO and waits for SUCCESS. This snapshot is the only way back once a node has started on \($to)."},
  "kubectl-apply": {
    title: "kubectl apply Elasticsearch \($to)", actor: "kubectl", target: "es01",
    run: "make kubectl-upgrade-apply", script: "upgrade.sh", args: ["step", "apply"],
    explain: "Fills \($to) into the Elasticsearch manifest in kubectl/manifests/stack/ (Kibana stays on \($from)), shows kubectl diff, then runs kubectl apply -f on the directory. The only change is spec.version of the Elasticsearch resource; kubectl returns at once and the operator does the rolling restart. Kibana follows in its own apply once every node runs \($to). kubectl keeps no history, so the applied files are saved as the next revision under generated/kubectl/applied/."},
  "roll-elasticsearch": {
    title: "Operator rolls Elasticsearch to \($to)", actor: "eck-operator", target: "es01",
    run: "make kubectl-stack-wait-es", script: "stack.sh", args: ["wait-es"],
    explain: "The operator restarts one node at a time: it deletes a pod and takes the next one once the new pod is back in the cluster and its own checks (predicates) allow another restart. That is not the same as a green cluster: on this stack it went on while health was still yellow, with replicas of the node that had just returned not assigned yet. Data nodes go first, then master nodes, highest ordinal first. The elected master is not kept for last: it is restarted when its turn comes and the cluster elects another. The step reports every node going down and rejoining, and ends when all six nodes run \($to) and the cluster is green. A node that cannot start fails the step."},
  "kubectl-apply-kibana": {
    title: "kubectl apply Kibana \($to)", actor: "kubectl", target: "kb01",
    run: "make kubectl-upgrade-apply-kibana", script: "upgrade.sh", args: ["step", "apply-kibana"],
    explain: "Now that every Elasticsearch node runs \($to), fills \($to) into the Kibana manifest as well and runs kubectl apply -f on the directory again; only the Kibana resource changes. Elasticsearch goes first because Kibana migrates its saved objects when it starts on a new version, and the older Kibana cannot read them afterwards. The operator enforces that order only when the minor or major version changes; within a minor it would start the new Kibana at once, and a failed Elasticsearch roll could then no longer be undone by applying the previous manifests. Two applies make the order explicit. The revision in between (Elasticsearch \($to), Kibana \($from)) is not kept as a rollback target."},
  "roll-kibana": {
    title: "Wait for Kibana to be available on \($to)", actor: "eck-operator", target: "kb01",
    run: "make kubectl-stack-wait-kb", script: "stack.sh", args: ["wait-kb"],
    explain: "The operator replaces the Kibana pod with one on \($to). Kibana migrates its saved objects as it starts; from then on Kibana \($from) can no longer start against this cluster. The step ends when Kibana reports available on \($to) through ingress."},
  "verify": {
    title: "Verify the upgrade", actor: "make", target: "es01",
    run: "make kubectl-upgrade-verify", script: "upgrade.sh", args: ["step", "verify"],
    explain: "Checks that every node runs \($to), the cluster is green, no workload index lost documents against the pre-upgrade counts, and that indexing and searching work. Then runs the general verification through ingress."},
  "traffic-report": {
    title: "Report the app error rate", actor: "app", target: "search-demo",
    run: "make kubectl-app-report", script: "upgrade.sh", args: ["step", "app-report"],
    explain: "Compares the app counters from before the run with now: operations that failed, and operations that only succeeded after a retry."},
  "traffic-restore": {
    title: "Return traffic to \($mode_after)", actor: "kubectl", target: "search-demo",
    run: "make kubectl-traffic-\($mode_after)", script: "app.sh", args: ["traffic", $mode_after],
    explain: "Sets the traffic mode of search-demo back to \($mode_after) with kubectl apply of its ConfigMap."},
  "app-start": {
    title: "Start the app", actor: "kubectl", target: "search-demo",
    run: "make kubectl-app-start", script: "app.sh", args: ["start"], env: {KUBECTL_TRAFFIC_MODE: $mode_after},
    explain: "Applies the search-demo manifests with at least one replica and the CA and credentials Elasticsearch has now, then waits until it is healthy. After a reinstall of the stack the operator has issued a new CA, so the copy the app held is stale; the step checks that the copy matches again."},
  "history": {
    title: "Record the applied manifests", actor: "kubectl", target: "es01",
    run: "make kubectl-history", script: "upgrade.sh", args: ["step", "history"],
    explain: "Saves the list of applied revisions (generated/kubectl/applied.tsv) and the node table with the run, and prints which revision the cluster holds."},

  # ── Rollback with kubectl apply ────────────────────────────────────────────
  "rollback-check": {
    title: "Check that applying the previous manifests is safe", actor: "make", target: "es01",
    run: "make kubectl-rollback-check", script: "rollback.sh", args: ["step", "check"],
    explain: "Finds the revision to return to (\($rollback_to)) and compares its Elasticsearch version with what the nodes run. Elasticsearch cannot be downgraded: once any node has started on a newer version, its data is in the new format and the rollback is refused. The same goes for Kibana once a newer Kibana has migrated the saved objects."},
  "kubectl-rollback": {
    title: "kubectl apply the previous manifests", actor: "kubectl", target: "es01",
    run: "make kubectl-rollback-apply", script: "rollback.sh", args: ["step", "apply"],
    explain: "Runs kubectl apply -f on the saved files of \($rollback_to). kubectl has no rollback command for these resources: going back means applying the earlier files again, which is why every apply is saved. The operator then removes whatever the failed change left behind."},
  "recover-elasticsearch": {
    title: "Operator returns Elasticsearch to the previous state", actor: "eck-operator", target: "es01",
    run: "make kubectl-stack-wait-es", script: "stack.sh", args: ["wait-es"], env: {KUBECTL_ROLL_STALL_SECONDS: "180"},
    explain: "The operator replaces any pod that was created from the failed spec. The step ends when all six nodes are back and the cluster is green on the previous version."},
  "recover-kibana": {
    title: "Operator returns Kibana to the previous state", actor: "eck-operator", target: "kb01",
    run: "make kubectl-stack-wait-kb", script: "stack.sh", args: ["wait-kb"], env: {KUBECTL_ROLL_STALL_SECONDS: "180"},
    explain: "The operator removes the Kibana pod of the failed spec. The step ends when the Kibana Deployment is fully rolled out and Kibana reports available."},
  "verify-stack": {
    title: "Verify the stack through ingress", actor: "make", target: "es01",
    run: "make kubectl-verify", script: "verify.sh",
    explain: "Checks the five components, the Elasticsearch version and node roles, Kibana, the app and the latest snapshot, all through the ingress hostnames."},

  # ── Rollback by restore ────────────────────────────────────────────────────
  "restore-check": {
    title: "Check the restore point", actor: "make", target: "es01",
    run: "make kubectl-restore-check", script: "restore.sh", args: ["step", "check"],
    explain: "Finds the version and snapshot recorded before the upgrade (\($restore_version), \($snapshot)) and confirms the snapshot is complete. Nothing is removed until this passes."},
  "stack-remove": {
    title: "Delete the failed stack", actor: "kubectl", target: "es01",
    run: "make kubectl-stack-remove", script: "stack.sh", args: ["delete"],
    env: {KUBECTL_STACK_DESCRIPTION: "deleted for the restore of \($snapshot)"},
    explain: "Runs kubectl delete -f on the Elasticsearch and Kibana manifests. The operator deletes the pods and their data volumes. MinIO is not part of these manifests: the snapshots stay."},
  "stack-install": {
    title: "kubectl apply the manifests with \($restore_version)", actor: "kubectl", target: "es01",
    run: "make kubectl-stack-apply KUBECTL_ES_VERSION=\($restore_version) KUBECTL_KB_VERSION=\($restore_version) KUBECTL_STACK_KIBANA=0",
    script: "stack.sh", args: ["apply"],
    env: {KUBECTL_ES_VERSION: $restore_version, KUBECTL_KB_VERSION: $restore_version, KUBECTL_STACK_KIBANA: "0",
          KUBECTL_STACK_DESCRIPTION: "install \($restore_version) again without Kibana, for the restore"},
    explain: "Applies the same manifests with \($restore_version), without the Kibana files for now: Kibana must not write to its indices while the snapshot is being restored."},
  "start-elasticsearch": {
    title: "Operator starts an empty Elasticsearch \($restore_version)", actor: "eck-operator", target: "es01",
    run: "make kubectl-stack-wait-es", script: "stack.sh", args: ["wait-es"],
    explain: "The operator creates six new nodes on new volumes. The step ends when the empty cluster is green on \($restore_version)."},
  "snapshot-repo": {
    title: "Register the snapshot repository again", actor: "elasticsearch", target: "es01",
    run: "make kubectl-snapshot-setup", script: "snapshot.sh", args: ["setup"],
    explain: "Registers the MinIO bucket as repository minio-s3 on the new cluster and has every node verify it. The snapshots taken by the old cluster are found in it."},
  "restore": {
    title: "Restore the pre-upgrade snapshot", actor: "elasticsearch", target: "es01",
    run: "make kubectl-restore-snapshot", script: "restore.sh", args: ["step", "restore"],
    explain: "Restores \($snapshot) through the snapshot API: the workload indices and data streams by name, the cluster state (templates, ILM policies), and the system indices of Kibana as the kibana feature state, which is why no Kibana may be running. The security feature state in the snapshot is left out: users and roles come from the manifests and Secrets this path applies. Waits until every restored shard is active."},
  "verify-restore": {
    title: "Compare document counts with the snapshot baseline", actor: "make", target: "es01",
    run: "make kubectl-restore-verify", script: "restore.sh", args: ["step", "verify"],
    explain: "Compares the document count of every workload index with the counts recorded when the snapshot was taken."},
  "start-kibana": {
    title: "Bring Kibana back", actor: "kubectl", target: "kb01",
    run: "make kubectl-stack", script: "restore.sh", args: ["step", "kibana"],
    explain: "Applies the full set of manifests, Kibana included, and waits until it is available. Kibana starts on the restored saved objects."},
  # ── Scenario steps ─────────────────────────────────────────────────────────
  "scenario-healthy": {
    title: "Record the healthy state", actor: "make", target: "es01",
    run: "make kubectl-scenario-step STEP=healthy", script: "scenario.sh", args: ["step", "healthy"],
    explain: "Requires a green cluster and an available Kibana, and records which Elasticsearch pods are running and the app counters, so the scenario can show afterwards what changed and what did not."},
  "scenario-break-kibana": {
    title: "kubectl apply a Kibana manifest with a broken setting", actor: "kubectl", target: "kb01",
    run: "make kubectl-stack-apply KUBECTL_STACK_KB_PATCH_FILE=generated/kubectl/kibana-broken.json",
    script: "scenario.sh", args: ["step", "break-kibana"],
    explain: "Injects the fault through the manifest only: the Kibana file gets a setting Kibana does not know (or an image that does not exist, KIBANA_BREAK=image) and is applied with the rest. The Elasticsearch manifest is unchanged. kubectl reports success: the API server only stores the object."},
  "scenario-es-unaffected": {
    title: "Show Elasticsearch is unaffected", actor: "make", target: "es01",
    run: "make kubectl-scenario-step STEP=es-unaffected", script: "scenario.sh", args: ["step", "es-unaffected"],
    explain: "Checks that the cluster is still green on the same version, that no Elasticsearch pod was restarted, that Kibana is still answered by its old pod, and what the app saw."},
  "scenario-serving": {
    title: "Show the cluster still serves on \($from)", actor: "make", target: "es01",
    run: "make kubectl-scenario-step STEP=serving", script: "scenario.sh", args: ["step", "serving"],
    explain: "The operator took one node down and its replacement cannot start. Checks that the remaining nodes still run \($from), that searching and indexing work, and what the app saw."},
  "scenario-declare-broken": {
    title: "Declare the upgrade broken", actor: "engineer", target: "es01",
    run: "make kubectl-scenario-step STEP=declare-broken", script: "scenario.sh", args: ["step", "declare-broken"],
    explain: "The upgrade to \($to) went through and every node runs it. The scenario now treats it as a failure found afterwards (an application that does not work on \($to)) that has to be undone."},

  "access": {
    title: "Refresh URLs and credentials", actor: "make",
    run: "make kubectl-creds", script: "access.sh",
    explain: "A reinstalled stack has a new elastic password and a new CA. Prints the access table again and saves it to generated/kubectl/access.txt."}
}'

# plan_build <key[=id]> ...: the plan as a JSON array, in the given order.
plan_build() {
  local keys
  keys="$(printf '%s\n' "$@" | jq -R . | jq -sc .)"
  jq -nc \
    --arg from "${PLAN_FROM}" --arg to "${PLAN_TO}" --arg type "${PLAN_TYPE}" \
    --arg mode "${PLAN_APP_MODE}" --arg mode_after "${PLAN_APP_MODE_AFTER}" \
    --arg rollback_to "${PLAN_ROLLBACK_TO}" \
    --arg restore_version "${PLAN_RESTORE_VERSION}" --arg snapshot "${PLAN_SNAPSHOT}" \
    --argjson keys "${keys}" \
    "${PLAN_CATALOG_JQ}"' as $catalog
    | [ $keys[] | split("=") as $k
        | ($catalog[$k[0]] // error("unknown plan step: " + $k[0]))
        | {id: ($k[1] // $k[0])} + . ]'
}

# plan_edit <plan json> <step id> <jq object>: change fields of one step.
#   plan_edit "${plan}" images '{expect: "failed", title: "…"}'
plan_edit() {
  printf '%s' "$1" | jq -c --arg id "$2" --argjson patch "$(jq -nc "$3")" \
    'map(if .id == $id then . + $patch else . end)'
}

# plan_app_state: set PLAN_APP_REPLICAS and PLAN_APP_MODE_AFTER from the app as it is now.
plan_app_state() {
  PLAN_APP_REPLICAS="$(kc_app_replicas)"
  PLAN_APP_REPLICAS="${PLAN_APP_REPLICAS:-0}"
  PLAN_APP_MODE_AFTER="$(kc_app_traffic_mode)"
  PLAN_APP_MODE_AFTER="${PLAN_APP_MODE_AFTER:-peak}"
}
