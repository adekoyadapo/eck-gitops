# Sources

Everything the Flow UI says about how ECK, Elasticsearch, Kibana, Helm and Argo
CD behave is listed here with where it comes from. If a statement is not backed
by one of these, the UI should say less, not more.

ECK source is quoted at commit `2f8ab6aa6eac640fd8c82a45b1201b0dc477272a` of
[elastic/cloud-on-k8s](https://github.com/elastic/cloud-on-k8s). Elastic docs are
quoted from [elastic/docs-content](https://github.com/elastic/docs-content) at
commit `d13843261fb36d66935ba313355f890af5efbf5d` (published under
`https://www.elastic.co/docs/<path without .md>`).

## Rolling upgrade of Elasticsearch

| Statement in the UI | Where it is used | Source |
|---|---|---|
| Nodes are restarted one at a time by default (`maxUnavailable` defaults to 1). | Production view "One node at a time"; operator "waiting on". | docs-content `deploy-manage/deploy/cloud-on-k8s/update-strategy.md` ("Default behavior"). |
| A cluster with fewer than three nodes is not rolled: for a version upgrade ECK restarts all nodes at once. | Elasticsearch hover card for small clusters (GitOps `es02`). | Same page, paragraph on non-HA setups; `upgrade.go` (full restart when not HA). |
| Order: master-ineligible nodes before master-eligible ones; within that, StatefulSet name ascending, highest ordinal first. | Roll-order badges on node tiles; production view order; `src/lib/topology.ts`. | `pkg/controller/elasticsearch/driver/stateful/upgrade_pods_deletion.go` (`sortCandidates`). |
| Data tiers go frozen → cold → warm → hot. | Production view (warm before hot). | `upgrade_predicates.go` and docs `docs/reference/upgrade-predicates.md` (`data_tier_with_higher_priority_must_be_upgraded_first`). |
| The predicate names and their meaning (`one_master_at_a_time`, `do_not_restart_healthy_node_if_MaxUnavailable_reached`, `require_started_replica`, `do_not_delete_pods_with_same_shards`, …). | Hover cards ("Held by"), operator "waiting on", production view. Wording in `src/lib/explain.ts`. | cloud-on-k8s `docs/reference/upgrade-predicates.md` (published as [Elasticsearch upgrade predicates](https://www.elastic.co/docs/reference/cloud-on-k8s/upgrade-predicates)). |
| Before deleting a Pod, ECK asks Elasticsearch for a node shutdown of type `restart` and waits until it is complete; the completed shutdown record is removed once the node is back. On versions without the shutdown API it disables replica allocation and flushes instead. | Notes in the replays; node hover card timeline. | `upgrade.go` (`prepareClusterForNodeRestart`), `node_shutdown.go`. |
| The operator deletes the Pod and the StatefulSet recreates it from the updated template (OnDelete update strategy), so nothing changes until the operator deletes a Pod. | "Operator picks up the new version" explanation; node hover card. | `upgrade.go`; docs-content `deploy-manage/deploy/cloud-on-k8s/nodes-orchestration.md`. |
| `status.inProgressOperations.upgrade` lists nodes with status and message, e.g. "Deleting pod for rolling upgrade". | Operator "waiting on"; Resources tab. | `upgrade.go` / `upgrade_pods_deletion.go` status reporting. |
| During a version upgrade the cluster can be yellow, because replicas of primaries on upgraded nodes cannot be assigned to nodes still on the old version, and ECK continues in that case. | Major-upgrade replay explanation; narrative. | `upgrade-predicates.md` (`if_yellow_only_restart_upgrading_nodes_with_unassigned_replicas`); `nodes-orchestration.md`. |
| Downgrading Elasticsearch is not supported, so the pre-upgrade snapshot is the way back. | Snapshot step explanation; production view; rollback explanation. | `nodes-orchestration.md` (limitations); `upgrade-on-eck.md`. |
| Three master-eligible nodes tolerate the loss of one, since an election needs two of three. | Production view "Dedicated master nodes". | docs-content `deploy-manage/production-guidance/availability-and-resilience/resilience-in-small-clusters.md`. |

## Kibana

| Statement | Source |
|---|---|
| A version change makes the operator use the `Recreate` Deployment strategy (old Pods stop before new ones start, so Kibana is briefly unavailable regardless of the replica count); other changes use `RollingUpdate`. | `pkg/controller/kibana/driver.go` (`getStrategyType`). |
| The Kibana upgrade starts only after the associated Elasticsearch cluster has been upgraded. | docs-content `deploy-manage/upgrade/deployment-or-cluster/upgrade-on-eck.md`. |

## Helm

| Statement | Source |
|---|---|
| `helm upgrade` of the `eck-stack` chart with `--set eck-elasticsearch.version=… --set eck-kibana.version=…` (or a values file) changes the Elasticsearch and Kibana resources; the operator then does the rolling work. | docs-content `deploy-manage/deploy/cloud-on-k8s/managing-deployments-using-helm-chart.md`. |
| `helm rollback` re-applies an earlier revision's manifests. For Elasticsearch it is only safe while no node has started on the new version, because downgrades are not supported. | Helm documentation for `helm rollback`; downgrade limitation above. |

## Argo CD (GitOps flow)

| Statement | Source |
|---|---|
| Resources are applied in sync waves from lowest to highest; Argo CD waits for each wave to be healthy; PostSync hooks run after all resources are synced and healthy. | [Argo CD sync phases and waves](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/). |
| This repo's waves: 0 PreSync check, 10 `es01`, 15 `es02`, 20 Kibana and ingress, 30 PostSync verification. | `charts/eck-stack/templates/*.yaml` and `templates/hooks/*-job.yaml` (`argocd.argoproj.io/sync-wave`). |

## This repository

| What | Source |
|---|---|
| GitOps step order (preflight, snapshot, scratch branch, push, off-peak traffic, Argo CD sync, gates, restore traffic) and commands. | `Makefile` (`scratch-branch`, `upgrade-push`, `upgrade-sync`, `verify-gates`), `scripts/upgrade.sh`, `scripts/upgrade_preflight.sh`, `scripts/upgrade_snapshot.sh`, `scripts/upgrade_sync.sh`, `scripts/traffic.sh`. |
| PostSync job checks green health, node versions, documents and smoke queries. | `charts/eck-stack/templates/hooks/postsync-job.yaml`. |
| One-line version bump in `charts/eck-stack/values.yaml`; allowed versions in `config/versions.yaml`. | Those files. |
| Traffic modes: peak about 30 writes and 60 searches per second; off-peak about 3 and 6; ConfigMap `search-app-traffic`. | `docs/APP_STRATEGY.md`, `manifests/app/01-configmap-traffic.yaml`. |
| Event, state, replay and API shapes; load behaviour (§5). | `docs/flow/CONTRACT.md`. |

## Assumptions and things not confirmed

These are used in the illustrative replays and are marked here so nobody takes
them as fact:

- **Helm path names.** The Helm path was not built when these replays were
  written. Target names (`make helm-preflight`, `helm-app-stop`, `helm-snapshot`,
  `helm-verify`, `helm-app-start`, `helm-restore`, `helm-scenario-*`) and
  `helm/values/eck-stack.yaml` are guesses. Release, namespace and chart names
  and versions (operator chart 3.6.0, `eck-stack` 0.21.0, Pod names
  `es01-es-master-N` / `es01-es-data-N`) follow the contract. The ingress-nginx
  and MinIO chart versions shown in the Helm tab are placeholders.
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
