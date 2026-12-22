# Sources

Everything Elastic Orchestrator Flow says about how ECK, ECE, Elasticsearch,
Kibana, Helm and Argo CD behave is listed here with where it comes from. If a
statement is not backed by one of these, the UI should say less, not more.

ECK source is quoted at tag `v3.6.0`, commit
`dd1edd883c5829c36073afefc7de06c3e965974a`, of
[elastic/cloud-on-k8s](https://github.com/elastic/cloud-on-k8s); that is the
operator version the Helm path installs (`eck-operator` chart 3.6.0). Earlier
versions of this file cited `2f8ab6aa`, which is 3.4.1. Paths below are relative
to `pkg/controller/` unless they start with `docs/`. Elastic docs are
quoted from [elastic/docs-content](https://github.com/elastic/docs-content) at
commit `d13843261fb36d66935ba313355f890af5efbf5d` (published under
`https://www.elastic.co/docs/<path without .md>`).

## Rolling upgrade of Elasticsearch

| Statement in the UI | Where it is used | Source |
|---|---|---|
| Nodes are restarted one at a time by default (`maxUnavailable` defaults to 1). | Production view "One node at a time"; operator "waiting on". | docs-content `deploy-manage/deploy/cloud-on-k8s/update-strategy.md` ("Default behavior"). |
| A cluster with fewer than three nodes is not rolled: for a version upgrade ECK restarts all nodes at once. | Elasticsearch hover card for small clusters (GitOps `es02`). | Same page, paragraph on non-HA setups; `upgrade.go` (full restart when not HA). |
| Expected order: master-ineligible nodes before master-eligible ones; within that, StatefulSet name ascending, highest ordinal first. Shown as "expected priority", because predicates can defer a node, and the elected master is not placed last. | Priority badges on node tiles; production view; `src/lib/topology.ts`. | `elasticsearch/driver/stateful/upgrade_pods_deletion.go` (`sortCandidates`). |
| Data tiers go frozen → cold → warm → hot. | Production view (warm before hot). | `elasticsearch/driver/stateful/upgrade_predicates.go` and `docs/reference/upgrade-predicates.md` (`data_tier_with_higher_priority_must_be_upgraded_first`). |
| The predicate names and their meaning (`one_master_at_a_time`, `do_not_restart_healthy_node_if_MaxUnavailable_reached`, `require_started_replica`, `do_not_delete_pods_with_same_shards`, …). | Hover cards ("Held by"), operator "waiting on", production view. Wording in `src/lib/explain.ts`. | cloud-on-k8s `docs/reference/upgrade-predicates.md` (published as [Elasticsearch upgrade predicates](https://www.elastic.co/docs/reference/cloud-on-k8s/upgrade-predicates)). |
| Before deleting a Pod, ECK asks Elasticsearch for a node shutdown of type `restart` and waits until it is complete; the completed shutdown record is removed once the node is back. | Notes in the replays; node hover card timeline. | `elasticsearch/driver/stateful/upgrade.go` (`prepareClusterForNodeRestart`), `elasticsearch/shutdown/node.go`. |
| The operator deletes the Pod and the StatefulSet recreates it from the updated template (OnDelete update strategy), so nothing changes until the operator deletes a Pod. | "Operator picks up the new version" explanation; node hover card. | `elasticsearch/driver/stateful/upgrade.go`; docs-content `deploy-manage/deploy/cloud-on-k8s/nodes-orchestration.md`. |
| `status.inProgressOperations.upgrade.nodes` lists every node in the queue with its own status and message: `PENDING`; `PENDING` with a predicate and "Cannot restart node because of failed predicate"; `DELETED` with "Deleting pod for rolling upgrade". The UI shows every entry as reported and says "no wait reported" when the list is empty. | Operator card "Reported waits"; Tech panel; hover cards. | `elasticsearch/reconcile/status.go` (predicate message), `elasticsearch/driver/stateful/upgrade_pods_deletion.go` (deletion message). |
| An empty condition list means no data, not "all true". `ResourcesAwareManagement=False` is shown as benign: it means the operator could not compute CPU, memory and storage for every node, so it clears Desired Nodes instead of publishing them; it says nothing about the upgrade. | Conditions in the Resources tab and hover cards; `BENIGN_CONDITIONS` in `src/lib/explain.ts`. | `pkg/apis/elasticsearch/v1/status.go` (condition comment), `elasticsearch/driver/stateful/desired_nodes.go`; seen on the healthy idle cluster in `fixtures/real/live-helm-state.json`. |
| During a version upgrade the cluster can be yellow, because replicas of primaries on upgraded nodes cannot be assigned to nodes still on the old version, and ECK continues in that case. | Major-upgrade replay explanation; narrative. | `upgrade-predicates.md` (`if_yellow_only_restart_upgrading_nodes_with_unassigned_replicas`); `nodes-orchestration.md`. |
| Downgrading Elasticsearch is not supported, so the pre-upgrade snapshot is the way back. | Snapshot step explanation; production view; rollback explanation. | `nodes-orchestration.md` (limitations); `upgrade-on-eck.md`. |
| Three master-eligible nodes tolerate the loss of one, since an election needs two of three. | Production view "Dedicated master nodes". | docs-content `deploy-manage/production-guidance/availability-and-resilience/resilience-in-small-clusters.md`. |

## Kibana

| Statement | Source |
|---|---|
| A version change makes the operator use the `Recreate` Deployment strategy (old Pods stop before new ones start, so Kibana is briefly unavailable regardless of the replica count); other changes use `RollingUpdate`. | `kibana/driver.go` (`getStrategyType`). |
| ECK holds a Kibana version only when it is newer than the version Elasticsearch reports in the association, ignoring the patch: Kibana 8.19.26 may run next to Elasticsearch 8.19.5, so a patch upgrade can replace Kibana while Elasticsearch is still rolling. While held, ECK emits a Warning event with reason `Delayed`: "Delaying deployment of version X since the referenced elasticsearch is not upgraded yet". The UI says Kibana waits on Elasticsearch only when that event is reported, and otherwise words the timing as an expectation. | `association/conf.go` (`AllowVersion`), `common/events/events.go` (`EventReasonDelayed`). |
| The Kibana upgrade starts after the associated Elasticsearch cluster has been upgraded (docs wording, true for minor and major upgrades). | docs-content `deploy-manage/upgrade/deployment-or-cluster/upgrade-on-eck.md`; the rule above for patches. |

## Helm

| Statement | Source |
|---|---|
| `helm upgrade` of the `eck-stack` chart changes the Elasticsearch and Kibana resources; the operator then does the rolling work. | docs-content `deploy-manage/deploy/cloud-on-k8s/managing-deployments-using-helm-chart.md`. |
| Release names (`eck-operator`, `eck-stack`, `search-demo`), charts (`eck-operator-3.6.0`, `eck-stack-0.21.0`, `search-demo-0.1.0`), namespaces, hostnames (`*.127-0-0-1.sslip.io`) and revisions. | `fixtures/real/live-helm-state.json` and `live-helm-capture.json` (bridge captures of the Helm path); helm-path `helm/values/*.yaml`. |
| Make targets, step ids, step titles, commands and the plan of every Helm run (`make helm-patch`, `helm-upgrade`, `helm-scenario-*`, `helm-rollback-restore`, `helm-stack-wait-es`, `helm-creds`, …), and the detail formats ("(0m02s)", "(exit code N, 0m02s)", "not run: step X failed — …"). | helm-path `scripts/helm/plans.sh`, `runner.sh`, `lib.sh`, `scenario.sh`, `restore.sh`, `stack.sh`, `app.sh`, `upgrade.sh`, `rollback.sh`, `scripts/lib/flow_events.sh`; the recorded runs in `fixtures/real/events.jsonl`. |
| Restore order after a declared-broken upgrade: restore-check, app-stop, stack-remove, stack-install, start-elasticsearch, snapshot-repo, restore, verify-restore, start-kibana, app-start, verify, access, history. | helm-path `scripts/helm/plans.sh` and `restore.sh`; recorded runs `20261220-143652` and `20261220-145845`. |
| `helm rollback` re-applies an earlier revision's manifests. For Elasticsearch it is only safe while no node has started on the new version, because downgrades are not supported. | Helm documentation for `helm rollback`; downgrade limitation above. |

## kubectl

| Statement | Source |
|---|---|
| kubectl keeps no history of what it applied; each apply of the stack manifests is saved as a numbered copy, and a rollback is `kubectl apply` of an earlier copy, recorded as a new revision. | kubectl-path `scripts/kubectl/lib.sh` (`kc_record_revision`) and `rollback.sh`; `generated/kubectl/applied.tsv` of the run of 21 Dec 2026, reported by the bridge as `FlowState.kubectl`. |
| A revision is marked healthy once it was seen green with the operator caught up; only those are rollback targets. | kubectl-path `scripts/kubectl/lib.sh` (`kc_stack_healthy`, `kc_record_rollback_point`) and `rollback.sh` (`rollback_target`). |
| An upgrade is two applies: Elasticsearch first, Kibana once every node runs the new version. | kubectl-path `scripts/kubectl/upgrade.sh` (`step_apply`, `step_apply_kibana`); the reason is the Kibana rule under ECK above (a patch difference does not hold Kibana) and the bad-tag run of 21 Dec 2026, where Kibana 8.19.26 migrated the saved objects and Kibana 8.19.5 could not start after the rollback. |
| Make targets, step ids, step titles and commands of every kubectl run (`make kubectl-patch`, `kubectl-upgrade`, `kubectl-scenario-*`, `kubectl-rollback-restore`, …). | kubectl-path `scripts/kubectl/plans.sh`, `runner.sh`, `scenario.sh`, `restore.sh`, `stack.sh`, `upgrade.sh`, `rollback.sh`. |

## Elastic Cloud Enterprise (ECE)

| Statement | Source |
|---|---|
| An ECE upgrade is a deployment plan change sent to `PUT /api/v1/deployments/{id}` (or triggered from the ECE UI); the ECE control plane validates the plan and runs the Elasticsearch and Kibana upgrade steps sequentially, with no `make` actor on the cluster path. | `docs/ece/UPGRADE_FLOW.md`, `docs/ece/PLAN_STEPS.md`; Elastic Cloud Enterprise Deployments CRUD API documentation. |
| ECE upgrades by growing then shrinking: allocators start new containers on the target version, join them to the cluster and migrate data before retiring the old containers. | `docs/ece/UPGRADE_FLOW.md` ("Grow/Allocate Phase", "Migration/Restart Phase", "Shrink/Cleanup Phase"); `docs/ece/PLAN_STEPS.md`. |
| Known plan step IDs (`plan-validator`, `snapshot-before-change`, `allocate-instances`, `create-instances`, `rolling-upgrade`, `wait-elasticsearch-version`, `kibana-upgrade`, `apply-plan`, `set-user-settings`, `clean-up`, …); unknown step IDs render with a humanized fallback label and keep the raw ID in the tooltip. | `docs/ece/PLAN_STEPS.md`, `docs/ece/UPGRADE_FLOW.md`, live ECE 4.2.2 `plan_attempt_log` captures. |
| When a plan step fails, ECE records the error in `plan_attempt_log` and leaves the failed plan pending without rolling back automatically, while the existing instances stay live on the previous version until the pending plan is cancelled or replaced. | `docs/ece/PLAN_STEPS.md` ("4. Failure Scenarios"). |
| Optional traffic runner sends peak or off-peak reads and writes against Elasticsearch and records `ok`/`err` counts and any failed window. | `scripts/ece/traffic.py`, `scripts/ece/ece_api.py`. |

## Argo CD (GitOps flow)

| Statement | Source |
|---|---|
| Resources are applied in sync waves from lowest to highest; Argo CD waits for each wave to be healthy; PostSync hooks run after all resources are synced and healthy. | [Argo CD sync phases and waves](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/). |
| This repo's waves: 0 the ConfigMap and the `eck-stack-presync` job, 10 `es01`, 15 `es02`, 20 Kibana and ingress, 30 the `eck-stack-postsync` job (Kibana problems only warn there). | flow-bridge and helm-path `charts/eck-stack/templates/*.yaml`, `templates/hooks/presync-job.yaml`, `templates/hooks/postsync-job.yaml` (`argocd.argoproj.io/sync-wave`). |
| The version change is one commit on a scratch branch that sets `version`, `elasticsearch.version`, `kibana.version` and `hooks.targetCluster`, not a one-line edit. | flow-bridge `scripts/version_catalog.py` (`bump-values`). |

## This repository

| What | Source |
|---|---|
| GitOps step order (preflight, snapshot, scratch branch, push, off-peak traffic, Argo CD sync, gates, restore traffic) and commands. | `Makefile` (`scratch-branch`, `upgrade-push`, `upgrade-sync`, `verify-gates`), `scripts/upgrade.sh`, `scripts/upgrade_preflight.sh`, `scripts/upgrade_snapshot.sh`, `scripts/upgrade_sync.sh`, `scripts/traffic.sh`. |
| PostSync job checks green health, node versions, documents and smoke queries. | `charts/eck-stack/templates/hooks/postsync-job.yaml`. |
| Allowed versions in `config/versions.yaml`. | That file. |
| Traffic modes: peak about 30 writes and 60 searches per second; off-peak about 3 and 6; ConfigMap `search-app-traffic`. | `docs/APP_STRATEGY.md`, `manifests/app/01-configmap-traffic.yaml`. |
| Event, state, replay and API shapes; load behaviour (§5); generations and resets (§7). | flow-bridge `docs/flow/CONTRACT.md`, `scripts/lib/flow_events.sh`. |

## Assumptions and things not confirmed

These are used in the illustrative replays and are marked here so nobody takes
them as fact:

- **Simulated cluster state.** Replays marked "real step events · cluster
  simulated" carry the step events of a recorded Helm run unchanged, but the
  cluster state beside them (Pod phases, timings within a step, shard counts,
  traffic numbers) is simulated from those events. The recorded failed patch
  run carries no cluster state at all.
- **Synthetic runs.** The GitOps patch, the Helm app-stopped scenario and the
  hypothetical mid-roll crash are written in the real script formats but were
  never run. Pod names such as `kb01-kb-7d5c9f6b8-m2vkq` in them are invented.
- **Kibana health while a new Pod crash-loops and the old one still serves**
  is shown as `yellow`. Not checked against the Kibana controller.
- **Reported version** (`statusVersion`) is shown as the lowest version running
  on any node, which is what ECK reports; replays compute it that way.
- **Which master is elected next** after the elected master restarts is chosen
  by Elasticsearch; the replays pick one and the UI does not claim it is
  predictable.
- **Timings** in illustrative replays are compressed (a real image pull or
  shard recovery takes longer).
- `ReplayMeta.recordedAt` is read as the start of the recording.

## Logos

All logos are local files in `src/assets/logos/`; nothing is loaded from a CDN.

| File | Source |
|---|---|
| `elastic.svg`, `elasticsearch.svg`, `kibana.svg` | Elastic UI framework (EUI) logo icons. The middle bar of the Elasticsearch and Kibana marks is given an explicit fill because the originals rely on an EUI CSS class. The word "elastic" next to the mark is set in type; the official wordmark file was not available offline. |
| `kubernetes.svg`, `helm.svg`, `argocd.svg` | [cncf/artwork](https://github.com/cncf/artwork). |
| `git.svg` | [git-scm.com logo downloads](https://git-scm.com/downloads/logos). |
| `minio.svg` | [Simple Icons](https://simpleicons.org/) MinIO glyph, filled with the MinIO brand red. |
| `gitea.svg` | Gitea project logo. |

Other icons (engineer, make, ingress, search app, UI controls) come from
[Lucide](https://lucide.dev/) via the `lucide-react` package. Fonts are Inter,
Space Grotesk and JetBrains Mono from `@fontsource-variable`, bundled at build
time.
