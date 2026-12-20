#!/usr/bin/env bash
# The step catalogue of the Helm path's lifecycle runs. Sourced after lib.sh
# and runner.sh by upgrade.sh, rollback.sh, restore.sh and scenario.sh.
#
# Every entry is one step an engineer can run by hand (`run`), implemented by
# one stage script (`script` + `args`). A run is a list of entries:
#
#   RUNNER_PLAN="$(plan_build resolve images preflight snapshot helm-upgrade …)"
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
#   PLAN_RESTORE_VERSION        version helm-rollback-restore reinstalls
#   PLAN_SNAPSHOT               snapshot helm-rollback-restore restores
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
    run: "make helm-upgrade-plan", script: "upgrade.sh", args: ["step", "resolve"],
    explain: "Reads the version the nodes run now, picks the target (TARGET_VERSION, or the next step in config/versions.yaml) and checks the path with scripts/version_catalog.py: no downgrade, no skipped major, a 9.x upgrade only from the latest 8.19. Nothing in the cluster changes."},
  "images": {
    title: "Confirm the \($to) images exist", actor: "make", target: "docker.elastic.co",
    run: "make helm-upgrade-images", script: "upgrade.sh", args: ["step", "images"],
    explain: "Asks the registry for the Elasticsearch and Kibana images of \($to). A tag that does not exist would leave the first restarted node unable to start, so it is checked before anything changes."},
  "preflight": {
    title: "Preflight: health, versions, deprecations", actor: "make", target: "es01",
    run: "make helm-upgrade-preflight", script: "upgrade.sh", args: ["step", "preflight"],
    explain: "Requires a green cluster with every node on \($from), a deployed Helm release, an available Kibana, a reachable snapshot repository and data node disks below the low watermark, and reads the deprecation API. Critical deprecations stop a major upgrade."},
  "app-stop": {
    title: "Stop the app", actor: "helm", target: "search-demo",
    run: "make helm-app-stop", script: "app.sh", args: ["stop"],
    explain: "Scales search-demo to zero through its Helm release (replicas=0), so nothing writes to Elasticsearch while it changes."},
  "traffic": {
    title: (if $mode == $mode_after then "Keep live traffic (\($mode))" else "Switch traffic to \($mode)" end),
    actor: "helm", target: "search-demo",
    run: "make helm-traffic-\($mode)", script: "app.sh", args: ["traffic", $mode],
    explain: "Sets the traffic mode of search-demo to \($mode) through its Helm release. The app keeps indexing and searching during the upgrade, which is how the run measures what clients would see."},
  "snapshot": {
    title: "Take the pre-upgrade snapshot", actor: "elasticsearch", target: "es01",
    run: "make helm-upgrade-snapshot", script: "upgrade.sh", args: ["step", "snapshot"],
    explain: "Records the document count of every workload index, then snapshots the indices, Kibana and the cluster state to MinIO and waits for SUCCESS. This snapshot is the only way back once a node has started on \($to)."},
  "helm-upgrade": {
    title: "helm upgrade eck-stack to \($to)", actor: "helm", target: "eck-stack",
    run: "make helm-upgrade-apply", script: "upgrade.sh", args: ["step", "apply"],
    explain: "Runs helm upgrade for release eck-stack with the full values and the new version. Helm only changes spec.version of the Elasticsearch and Kibana resources and returns at once; the operator does the rolling restart."},
  "roll-elasticsearch": {
    title: "Operator rolls Elasticsearch to \($to)", actor: "eck-operator", target: "es01",
    run: "make helm-stack-wait-es", script: "stack.sh", args: ["wait-es"],
    explain: "The operator restarts one node at a time: it deletes a pod and takes the next one once the new pod is back in the cluster and its own checks (predicates) allow another restart. That is not the same as a green cluster: on this stack it went on while health was still yellow, with replicas of the node that had just returned not assigned yet. Data nodes go first, then master nodes, highest ordinal first. The elected master is not kept for last: it is restarted when its turn comes and the cluster elects another. The step reports every node going down and rejoining, and ends when all six nodes run \($to) and the cluster is green. A node that cannot start fails the step."},
  "roll-kibana": {
    title: "Wait for Kibana to be available on \($to)", actor: "eck-operator", target: "kb01",
    run: "make helm-stack-wait-kb", script: "stack.sh", args: ["wait-kb"],
    explain: "The operator replaces the Kibana pod. Within the same minor version (a patch upgrade) it reconciles Kibana at the same time as Elasticsearch, so Kibana can already be on \($to) while Elasticsearch nodes still run \($from). Only when the minor or major version changes does it hold Kibana back until Elasticsearch runs a version Kibana is compatible with; on this stack that was when the Elasticsearch resource reported \($to). Either way Kibana is usually done by the time this step starts. The step ends when Kibana reports available on \($to) through ingress."},
  "verify": {
    title: "Verify the upgrade", actor: "make", target: "es01",
    run: "make helm-upgrade-verify", script: "upgrade.sh", args: ["step", "verify"],
    explain: "Checks that every node runs \($to), the cluster is green, no workload index lost documents against the pre-upgrade counts, and that indexing and searching work. Then runs the general verification through ingress."},
  "traffic-report": {
    title: "Report the app error rate", actor: "app", target: "search-demo",
    run: "make helm-app-report", script: "upgrade.sh", args: ["step", "app-report"],
    explain: "Compares the app counters from before the run with now: operations that failed, and operations that only succeeded after a retry."},
  "traffic-restore": {
    title: "Return traffic to \($mode_after)", actor: "helm", target: "search-demo",
    run: "make helm-traffic-\($mode_after)", script: "app.sh", args: ["traffic", $mode_after],
    explain: "Sets the traffic mode of search-demo back to \($mode_after) through its Helm release."},
  "app-start": {
    title: "Start the app", actor: "helm", target: "search-demo",
    run: "make helm-app-start", script: "app.sh", args: ["start"], env: {HELM_TRAFFIC_MODE: $mode_after},
    explain: "Upgrades the search-demo release with at least one replica and the CA and credentials Elasticsearch has now, then waits until it is healthy. After a reinstall of the stack the operator has issued a new CA, so the copy the app held is stale; the step checks that the copy matches again."},
  "history": {
    title: "Record helm history", actor: "helm", target: "eck-stack",
    run: "make helm-history", script: "upgrade.sh", args: ["step", "history"],
    explain: "Saves helm history of eck-stack and the node table with the run, and prints where the release stands."},

  # ── Rollback with Helm ─────────────────────────────────────────────────────
  "rollback-check": {
    title: "Check that a Helm rollback is safe", actor: "make", target: "es01",
    run: "make helm-rollback-check", script: "rollback.sh", args: ["step", "check"],
    explain: "Finds the revision to return to (\($rollback_to)) and compares its Elasticsearch version with what the nodes run. Elasticsearch cannot be downgraded: once any node has started on a newer version, its data is in the new format and a Helm rollback is refused."},
  "helm-rollback": {
    title: "helm rollback eck-stack", actor: "helm", target: "eck-stack",
    run: "make helm-rollback-apply", script: "rollback.sh", args: ["step", "apply"],
    explain: "Runs helm rollback for release eck-stack to \($rollback_to). Helm puts the previous manifests back; the operator then removes whatever the failed change left behind."},
  "recover-elasticsearch": {
    title: "Operator returns Elasticsearch to the previous state", actor: "eck-operator", target: "es01",
    run: "make helm-stack-wait-es", script: "stack.sh", args: ["wait-es"], env: {HELM_ROLL_STALL_SECONDS: "180"},
    explain: "The operator replaces any pod that was created from the failed spec. The step ends when all six nodes are back and the cluster is green on the previous version."},
  "recover-kibana": {
    title: "Operator returns Kibana to the previous state", actor: "eck-operator", target: "kb01",
    run: "make helm-stack-wait-kb", script: "stack.sh", args: ["wait-kb"], env: {HELM_ROLL_STALL_SECONDS: "180"},
    explain: "The operator removes the Kibana pod of the failed spec. The step ends when the Kibana Deployment is fully rolled out and Kibana reports available."},
  "verify-stack": {
    title: "Verify the stack through ingress", actor: "make", target: "es01",
    run: "make helm-verify", script: "verify.sh",
    explain: "Checks the five Helm releases, the Elasticsearch version and node roles, Kibana, the app and the latest snapshot, all through the ingress hostnames."},

  # ── Rollback by restore ────────────────────────────────────────────────────
  "restore-check": {
    title: "Check the restore point", actor: "make", target: "es01",
    run: "make helm-restore-check", script: "restore.sh", args: ["step", "check"],
    explain: "Finds the version and snapshot recorded before the upgrade (\($restore_version), \($snapshot)) and confirms the snapshot is complete. Nothing is removed until this passes."},
  "stack-remove": {
    title: "Remove the failed stack", actor: "helm", target: "eck-stack",
    run: "make helm-stack-remove", script: "stack.sh", args: ["uninstall"],
    explain: "Runs helm uninstall for release eck-stack. The operator deletes the Elasticsearch and Kibana pods and their data volumes. MinIO is a separate release: the snapshots stay."},
  "stack-install": {
    title: "Install eck-stack again on \($restore_version)", actor: "helm", target: "eck-stack",
    run: "make helm-stack-apply HELM_ES_VERSION=\($restore_version) HELM_KB_VERSION=\($restore_version) HELM_STACK_KIBANA=0",
    script: "stack.sh", args: ["apply"],
    env: {HELM_ES_VERSION: $restore_version, HELM_KB_VERSION: $restore_version, HELM_STACK_KIBANA: "0"},
    explain: "Installs the release again with the same values at \($restore_version), without Kibana for now: Kibana must not write to its indices while the snapshot is being restored."},
  "start-elasticsearch": {
    title: "Operator starts an empty Elasticsearch \($restore_version)", actor: "eck-operator", target: "es01",
    run: "make helm-stack-wait-es", script: "stack.sh", args: ["wait-es"],
    explain: "The operator creates six new nodes on new volumes. The step ends when the empty cluster is green on \($restore_version)."},
  "snapshot-repo": {
    title: "Register the snapshot repository again", actor: "elasticsearch", target: "es01",
    run: "make helm-snapshot-setup", script: "snapshot.sh", args: ["setup"],
    explain: "Registers the MinIO bucket as repository minio-s3 on the new cluster and has every node verify it. The snapshots taken by the old cluster are found in it."},
  "restore": {
    title: "Restore the pre-upgrade snapshot", actor: "elasticsearch", target: "es01",
    run: "make helm-restore-snapshot", script: "restore.sh", args: ["step", "restore"],
    explain: "Restores \($snapshot) through the snapshot API: the workload indices and data streams by name, the cluster state (templates, ILM policies), and the system indices of Kibana as the kibana feature state, which is why no Kibana may be running. The security feature state in the snapshot is left out: users and roles come from the Helm release. Waits until every restored shard is active."},
  "verify-restore": {
    title: "Compare document counts with the snapshot baseline", actor: "make", target: "es01",
    run: "make helm-restore-verify", script: "restore.sh", args: ["step", "verify"],
    explain: "Compares the document count of every workload index with the counts recorded when the snapshot was taken."},
  "start-kibana": {
    title: "Bring Kibana back", actor: "helm", target: "kb01",
    run: "make helm-stack", script: "restore.sh", args: ["step", "kibana"],
    explain: "Runs helm upgrade for eck-stack with Kibana enabled again and waits until it is available. Kibana starts on the restored saved objects."},
  # ── Scenario steps ─────────────────────────────────────────────────────────
  "scenario-healthy": {
    title: "Record the healthy state", actor: "make", target: "es01",
    run: "make helm-scenario-step STEP=healthy", script: "scenario.sh", args: ["step", "healthy"],
    explain: "Requires a green cluster and an available Kibana, and records which Elasticsearch pods are running and the app counters, so the scenario can show afterwards what changed and what did not."},
  "scenario-break-kibana": {
    title: "helm upgrade eck-stack with a broken Kibana setting", actor: "helm", target: "eck-stack",
    run: "make helm-stack-apply HELM_STACK_EXTRA_VALUES=generated/helm/values/kibana-broken.yaml",
    script: "scenario.sh", args: ["step", "break-kibana"],
    explain: "Injects the fault through Helm values only: one more values file that gives Kibana a setting it does not know (or an image that does not exist, KIBANA_BREAK=image). The Elasticsearch values are unchanged. Helm reports success: it only stores the manifest."},
  "scenario-es-unaffected": {
    title: "Show Elasticsearch is unaffected", actor: "make", target: "es01",
    run: "make helm-scenario-step STEP=es-unaffected", script: "scenario.sh", args: ["step", "es-unaffected"],
    explain: "Checks that the cluster is still green on the same version, that no Elasticsearch pod was restarted, that Kibana is still answered by its old pod, and what the app saw."},
  "scenario-serving": {
    title: "Show the cluster still serves on \($from)", actor: "make", target: "es01",
    run: "make helm-scenario-step STEP=serving", script: "scenario.sh", args: ["step", "serving"],
    explain: "The operator took one node down and its replacement cannot start. Checks that the remaining nodes still run \($from), that searching and indexing work, and what the app saw."},
  "scenario-declare-broken": {
    title: "Declare the upgrade broken", actor: "engineer", target: "es01",
    run: "make helm-scenario-step STEP=declare-broken", script: "scenario.sh", args: ["step", "declare-broken"],
    explain: "The upgrade to \($to) went through and every node runs it. The scenario now treats it as a failure found afterwards (an application that does not work on \($to)) that has to be undone."},

  "access": {
    title: "Refresh URLs and credentials", actor: "make",
    run: "make helm-creds", script: "access.sh",
    explain: "A reinstalled stack has a new elastic password and a new CA. Prints the access table again and saves it to generated/helm/access.txt."}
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
  PLAN_APP_REPLICAS="$(helm_app_replicas)"
  PLAN_APP_REPLICAS="${PLAN_APP_REPLICAS:-0}"
  PLAN_APP_MODE_AFTER="$(helm_release_value "${APP_RELEASE}" "${APP_NS}" '.traffic.mode')"
  PLAN_APP_MODE_AFTER="${PLAN_APP_MODE_AFTER:-peak}"
}
