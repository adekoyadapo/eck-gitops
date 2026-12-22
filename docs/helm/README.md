# Helm path

The Helm path builds the same demo stack as the [GitOps path](../../README.md#gitops-path-details), with the Helm CLI as the
only tool that writes to Kubernetes. There is no Argo CD and no Gitea: the desired state
is the values files in `helm/values/` plus two small local charts, and a change reaches
the cluster when someone runs `helm upgrade`. See also the [kubectl path](../kubectl/README.md), the [ECE path](../ece/README.md), and [Elastic Orchestrator Flow](../flow/README.md).

```bash
cp .env.example .env     # once
make helm-up             # about 4 minutes from no cluster
make helm-status
make helm-patch          # 8.19.5 → 8.19.26, about 12 minutes
make helm-upgrade        # 8.19.26 → 9.4.10, about 13 minutes
make helm-teardown
```

`make helm-up` ends with a table of URLs and credentials. Everything it generates lives
under `generated/helm/`.

Contents: [what it builds](#what-it-builds),
[what is demo-grade about it](#what-is-demo-grade-about-it), [targets](#targets),
[upgrading](#upgrading), [app control](#app-control), [rolling back](#rolling-back),
[scenarios](#scenarios), [run files](#run-files), [layout](#layout),
[how the pieces fit](#how-the-pieces-fit), [flow events](#flow-events).

## What it builds

| Piece | Namespace | Helm release | Chart | Pin |
| --- | --- | --- | --- | --- |
| Ingress controller | `ingress-nginx` | `ingress-nginx` | `ingress-nginx/ingress-nginx` | 4.15.1 |
| ECK operator | `elastic-system` | `elastic-operator` | `elastic/eck-operator` | 3.6.0 |
| MinIO (snapshot store) | `minio` | `minio` | `helm/charts/minio` | in git |
| Elasticsearch `es01` and Kibana `kb01` | `elastic-stack` | `eck-stack` | `elastic/eck-stack` | 0.21.0 |
| Demo app | `search-demo` | `search-demo` | `helm/charts/search-demo` | in git |

The k3d cluster is `eck-helm` (kube context `k3d-eck-helm`): one server, three agents,
traefik disabled, host ports 80 and 443 on the load balancer.

Elasticsearch starts at the `config/versions.yaml` baseline with two node sets:

| Node set | Pods | Roles | Memory request |
| --- | --- | --- | --- |
| `master` | `es01-es-master-0..2` | `master` | 1536 Mi each |
| `data` | `es01-es-data-0..2` | `data`, `ingest` | 2560 Mi each |

For Elasticsearch the memory request equals the limit. The whole stack requests about
14 Gi of memory: 12 Gi for the six nodes, 1 Gi for Kibana and just under 1 Gi for the
rest.

Client traffic reaches the data nodes only: the `es01-es-http` Service, which ingress,
Kibana and the demo app use, selects pods with `node-master: "false"`. The three
masters do cluster coordination and nothing else.

Hostnames follow the GitOps path: `es01`, `kb01`, `minio`, `s3` and `search` under
`<HOST_IP_DASHED>.sslip.io`.

The paths cannot run at the same time because every cluster publishes host ports 80
and 443. `make helm-up` refuses to start while the `eck-gitops` cluster or the
`eck-kubectl` cluster of the [kubectl path](../kubectl/README.md) exists.

## What is demo-grade about it

This is a rehearsal stack on one machine. Two things are done in a way a production
cluster should not copy.

**Secrets travel through Helm values.** To keep every object inside a Helm release, the
MinIO root credentials, the MinIO TLS private key, the S3 keys for Elasticsearch and
the demo app's Elasticsearch password are passed to `helm upgrade` as values. Helm
stores the values of every revision in a Secret in the release namespace
(`sh.helm.release.v1.<release>.v<n>`), so anyone who can read Secrets there, or run
`helm get values`, can read them, for as long as the revision is kept. The files under
`generated/helm/` are mode 600 and nothing secret is written to the flow events. In
production the Secrets would exist before the release and be referenced by name:
created by External Secrets Operator or the Secrets Store CSI driver from Vault or a
cloud secret manager, or kept encrypted in git with SOPS or Sealed Secrets, with
certificates issued by cert-manager.

**The topology is sized for a laptop.**

| Here | Production |
| --- | --- |
| The operator's default pod anti-affinity, which is only *preferred*, on the host name; no zone spread. Two Elasticsearch pods can share a k3d node | Required anti-affinity per node set and `topologySpreadConstraints` across zones, with zone awareness in Elasticsearch |
| One default PodDisruptionBudget for all six pods (`es01-es-default`), which allows one pod to be away when the cluster is green | Budgets that fit the node sets, so that draining a machine cannot take a master and a data node at once |
| The operator's default `updateStrategy`: one node unavailable at a time | Chosen deliberately, with the change budget matched to shard replicas |
| `local-path` volumes on the machine's disk (1 Gi per master, 4 Gi per data node) and `node.store.allow_mmap: false` | Network or NVMe storage classes with expansion, `vm.max_map_count` set on the nodes and mmap on |
| Ingress talks TLS to Elasticsearch and Kibana without verifying the certificate (`proxy-ssl-verify: "false"`), and the scripts call `curl -k` against the sslip.io names | Certificates from a CA the clients trust, verified end to end |
| One replica each of the operator, Kibana, MinIO and ingress-nginx | At least two of each, and an object store that is not a single pod |

## Targets

| Target | What it does |
| --- | --- |
| `make helm-up` | Runs every stage below in order and prints the access table |
| `make helm-teardown` | Deletes the `eck-helm` cluster and `generated/helm/`. Asks first; `FORCE=1` skips the prompt. Without a terminal to ask on it refuses unless `FORCE=1` is set |
| `make helm-status` | Releases, `eck-stack` release history, Elasticsearch and Kibana health, node versions and roles, snapshots |
| `make helm-patch`, `make helm-upgrade` | Upgrade to the latest patch, or to the next version the catalog allows ([Upgrading](#upgrading)) |
| `make helm-rollback`, `make helm-rollback-restore` | The two ways back ([Rolling back](#rolling-back)) |
| `make helm-scenario-…` | Five rehearsals of upgrades that go well and badly ([Scenarios](#scenarios)) |
| `make helm-verify` | Read-only checks through ingress; fails if anything is off |
| `make helm-creds` | URLs and credentials; writes `generated/helm/access.txt` |
| `make helm-urls` | URLs without passwords |
| `make helm-lint` | `helm lint` on the local charts, `bash -n` and shellcheck on `scripts/helm` |
| `make helm-template` | Renders the local charts with sample values; needs no cluster |

Stages, in the order `make helm-up` runs them. Each one can be run alone and run again.

| Target | Flow step | What it does |
| --- | --- | --- |
| `helm-preflight` | `preflight` | Tools, Helm version, Docker memory, ports; writes `generated/helm/runtime.env` |
| `helm-cluster` | `cluster` | Creates the k3d cluster, or starts it if it is stopped |
| `helm-ingress` | `ingress` | Installs ingress-nginx |
| `helm-operator` | `operator` | Installs the ECK operator and its CRDs |
| `helm-minio` | `minio` | Installs MinIO with TLS, a retained PVC and the snapshot bucket |
| `helm-stack-apply` | `helm-upgrade` | `helm upgrade --install eck-stack`; returns as soon as Helm does |
| `helm-stack-wait-es` | `roll-elasticsearch` | Follows the operator until `es01` is green with six nodes on the desired version |
| `helm-stack-wait-kb` | `roll-kibana` | Waits until `kb01` is available |
| `helm-seed` | `seed` | ILM policies, index templates, the orders index and the logs data stream |
| `helm-app-build` | `app-build` | Builds the `search-demo` image and imports it into the cluster |
| `helm-app` | `app-start` | Installs the demo app |
| `helm-snapshot-setup` | `snapshot-repo` | Registers the `minio-s3` repository and the SLM policy |
| `helm-snapshot-baseline` | `snapshot` | Takes the baseline snapshot, or reuses the one for this version |
| `helm-verify` | `verify` | Checks the result through ingress |
| `helm-creds` | `access` | Prints and saves the access table |

`helm-stack` runs the apply and both waits. `helm-snapshot`, `helm-snapshot-verify` and
`helm-snapshot-list` take, check and list snapshots by hand.

### Settings

Settings live in `.env`. Because the `Makefile` includes `.env`, a value that is set
there wins over the shell environment; to override one for a single run, pass it as a
make argument:

```bash
make helm-stack HELM_ES_VERSION=8.19.26 HELM_KB_VERSION=8.19.26
make helm-app HELM_TRAFFIC_MODE=offpeak
make helm-snapshot-baseline FORCE_SNAPSHOT=1
```

| Setting | Default | Meaning |
| --- | --- | --- |
| `HELM_INGRESS_NGINX_CHART_VERSION` | `4.15.1` | ingress-nginx chart pin |
| `HELM_ECK_OPERATOR_CHART_VERSION` | `3.6.0` | ECK operator chart pin |
| `HELM_ECK_STACK_CHART_VERSION` | `0.21.0` | eck-stack chart pin |
| `HELM_ES_VERSION`, `HELM_KB_VERSION` | unset | Stack version to apply (see below) |
| `HELM_TRAFFIC_MODE` | unset | `peak`, `offpeak` or `pause` for the demo app |
| `HELM_STACK_TIMEOUT` | `1500` | Seconds to wait for Elasticsearch and Kibana |
| `HELM_SLM_POLICY` | `eck-helm-critical` | Name of the SLM policy |
| `TARGET_VERSION` | the catalog's next step | Version for `helm-patch`, `helm-upgrade` and the scenarios |
| `APP_DURING_UPGRADE` | `offpeak` | What the app does during an upgrade: `offpeak`, `peak`, `pause`, `keep` or `stop` |
| `APP_MAX_FAIL_PCT` | `1` | Highest share of app operations, in percent, that may fail in `helm-scenario-live-traffic` |
| `GATED_YES` | `0` | `1` answers every gate of a gated run and the restore prompt |
| `ROLLBACK_REVISION` | last healthy revision | Revision `make helm-rollback` returns to |
| `RESTORE_VERSION`, `SNAPSHOT_NAME` | from the last upgrade | Version and snapshot for `make helm-rollback-restore` |
| `SCENARIO_TRAFFIC` | `peak` | Traffic during the live-traffic, bad-tag and kibana-fail scenarios |
| `KIBANA_BREAK` | `config` | How `helm-scenario-kibana-fail` breaks Kibana: `config` (unknown setting) or `image` (missing tag) |
| `HELM_ROLL_STALL_SECONDS` | `60` | Seconds a pod may fail to start before a rollout is reported as stuck |
| `HELM_RESTORE_TIMEOUT` | `900` | Seconds to wait for a snapshot restore |
| `HELM` | resolved by `scripts/common.sh` | Helm binary to use when the first `helm` on `PATH` is not Helm |

When `HELM_ES_VERSION` is unset, a new cluster starts at the catalog baseline and a
running cluster keeps the version its `eck-stack` release already has. That is what
makes a second `make helm-up` safe after an upgrade: it never rolls the cluster back to
the baseline.

## Upgrading

An upgrade is one `helm upgrade` of `eck-stack` with the same values and a new version.
The operator does the rest. Everything around that command (choosing the version,
checking, taking a snapshot, following the operator, verifying) is a script behind a make
target, so the sequence can be run as one command or one step at a time.

```bash
make helm-patch                          # latest patch of the current minor: 8.19.5 → 8.19.26
make helm-upgrade                        # next step the catalog allows:      8.19.26 → 9.4.10
make helm-upgrade TARGET_VERSION=9.5.8   # a version you choose; the catalog must allow the step
make helm-upgrade-gated                  # the same sequence, stopping before each step
make helm-upgrade-status                 # where an upgrade stands
```

The version path comes from `config/versions.yaml` through `scripts/version_catalog.py`,
the same rules as the GitOps path: a patch stays in the minor, an upgrade goes one allowed
step, and anything else is refused with the list of valid next steps. When the catalog
has nothing newer, the target says so and stops.

### The sequence

`make helm-patch` and `make helm-upgrade` run these steps in this order. The last column
is the target that runs the same step by hand.

| # | Flow step | What it does | By hand |
| --- | --- | --- | --- |
| 1 | `resolve` | Reads the version the nodes run, picks the target, validates the step against the catalog, writes the plan to `generated/helm/upgrade.env` | `make helm-upgrade-plan` (`UPGRADE_MODE=patch` for a patch) |
| 2 | `images` | Asks the registry whether the Elasticsearch and Kibana images of the target exist | `make helm-upgrade-images` |
| 3 | `preflight` | Release deployed, `es01` Ready and green, every node on one version, Kibana available, snapshot repository verified by every node, data node disk below the low watermark, deprecations (critical ones block a major upgrade), Kibana Upgrade Assistant for a major | `make helm-upgrade-preflight` |
| 4 | `traffic` or `app-stop` | Sets the app's traffic for the upgrade, or stops the app | `make helm-traffic-offpeak`, `make helm-app-stop` |
| 5 | `snapshot` | Records the document count of every workload index, then takes `pre-upgrade-<from>-to-<to>-<time>` and waits for SUCCESS | `make helm-upgrade-snapshot` |
| 6 | `helm-upgrade` | `helm upgrade eck-stack` with the full values and the new version. Returns in a few seconds | `make helm-upgrade-apply` |
| 7 | `roll-elasticsearch` | Follows the operator node by node until all six nodes run the target and the cluster is green | `make helm-stack-wait-es` |
| 8 | `roll-kibana` | Waits until Kibana is available on the target | `make helm-stack-wait-kb` |
| 9 | `verify` | Every node on the target, health green, Kibana on the target, document counts against the pre-upgrade counts, an index and search smoke test, then `make helm-verify` | `make helm-upgrade-verify` |
| 10 | `traffic-report` | App error rate between the preflight and now | `make helm-app-report` |
| 11 | `traffic-restore` or `app-start` | Puts the app back as it was before the upgrade | `make helm-traffic-peak`, `make helm-app-start` |
| 12 | `history` | `helm history eck-stack` and the node table, saved with the run | `make helm-history` |

`APP_DURING_UPGRADE` chooses step 4: `offpeak` (default), `peak`, `pause`, `keep` (leave
the app alone) or `stop` (scale to zero, start again at the end).

The gated targets (`helm-upgrade-gated`, `helm-patch-gated`) print, before each step, what
it is about to do, why, and the make target that does it by hand, then wait for ENTER.
Anything else stops the run there; the steps that did not run are recorded as skipped.
`GATED_YES=1` answers every gate.

Document counts: while the app writes, the check is that no index has fewer documents
than before the upgrade. When the app was stopped for the whole upgrade the counts must
be equal. Index names are compared without the `shrink-<id>-` prefix ILM adds in the warm
phase.

### What the operator does

Measured on this stack (three masters, three data nodes, one Kibana) with ECK 3.6.0.
Per-run status and restart-order traces are written locally to `generated/helm/runs/<run id>/`, and fresh replays can be recorded into `tools/flow/replays/` with `make flow` and `make flow-record`.

- **Order.** One node at a time. The data node set first, highest ordinal first
  (`data-2`, `data-1`, `data-0`), then the masters (`master-2`, `master-1`, `master-0`).
  The order was the same in every run. The operator does not leave the elected master
  for last: it restarts whichever master is elected when that pod's turn comes. In five
  of eight runs the elected master (`master-1`, once `master-2`) went down, the cluster
  elected `master-0`, which was still on the old version, and `master-0` was then
  restarted while elected. In the other three only one elected master was restarted.
- **Time.** A node was away for 84 to 117 seconds. Six nodes took about ten minutes,
  for a patch as for a major upgrade.
- **Availability.** `status.availableNodes` stayed at 5 for the whole roll. Health moved
  between green, yellow and, for a few seconds at a time, `unknown`. The demo app lost no
  request in any run (0 failed, 0 retried). A probe through ingress every two seconds
  during the 8.19.26 → 9.4.10 upgrade got an answer from Elasticsearch every time (307
  of 307), always from a data node: the masters are not behind the HTTP service, so
  restarting them is invisible to clients.
- **`status.inProgressOperations.upgrade.nodes`** lists only the nodes of the node set
  being upgraded that have not come back yet. The node being restarted is `DELETED` with
  the message "Deleting pod for rolling upgrade"; the others are `PENDING`, with the
  predicate `do_not_restart_healthy_node_if_MaxUnavailable_reached` while one node is
  away. A node leaves the list once it is back. The list can be empty while the first
  node of the roll is away.
- **Conditions.** `ReconciliationComplete` is `False` during the roll with messages such
  as "Expecting deletion for Pods: es01-es-data-2", "Non-master StatefulSets are still
  upgrading", "Nodes upgrade: some nodes are not back in the cluster yet" and "Desired
  nodes API must be cleared". `RunningDesiredVersion` is `False` ("Upgrading from 8.19.26
  to 9.4.10") until the last node has been taken down, and turns `True` while that node
  is still away.
- **`status.version`** is the lowest version among the running nodes. It changes to the
  target only when the last old node goes down.
- **Kibana.** On a patch upgrade the operator replaced the Kibana pod straight after
  `helm upgrade`, while the first Elasticsearch node was restarting. On a minor and a
  major upgrade it held Kibana back until `status.version` of Elasticsearch showed the
  target, then stopped the old pod before starting the new one; Kibana answered 503
  through ingress for 48 to 90 seconds.
- **A pod that cannot start.** With an image tag that does not exist, Helm still reports
  "Upgrade complete". The operator deletes `es01-es-data-2`, the new pod stays in
  `ImagePullBackOff`, and the operator restarts nobody else. The cluster stays on the old
  version with five nodes, yellow, and keeps serving.

`make helm-stack-wait-es` prints a line for each node as it goes down and as it rejoins,
and writes the order with times to `generated/helm/runs/<run>/roll-elasticsearch.order.tsv`.
It reports a rollout as stuck when a pod has not been able to pull its image for
`HELM_ROLL_STALL_SECONDS` (60; a crash-looping pod gets twice as long) instead of waiting
for the full timeout. A pod counts as crash-looping when it shows `CrashLoopBackOff` or
is not ready after two container restarts: the waiting reason alone is visible for only
part of each cycle, and relying on it once took the watcher four minutes to notice.

### Disk

All k3d nodes share the Docker disk, and every upgrade pulls one more Elasticsearch and
Kibana image onto each node. After four versions the disk here was 89 % full. Two things
happen at 85 %: the kubelet starts removing unused images, and Elasticsearch stops
assigning replicas to the node (the low disk watermark). In one run the six nodes were
on the new version after nine minutes and the cluster then stayed yellow for four more,
until the kubelet had freed space.

The upgrade preflight therefore fails when a data node's disk is at or above the low
watermark and warns within five points of it. `make helm-prune-images` removes the
unused images from the nodes (81 % → 44 % here) and imports the app image again.

### Status

`make helm-status` now includes the release history of `eck-stack`. `make
helm-upgrade-status` shows where an upgrade stands: the recorded plan and its status,
the release history with the Elasticsearch version of each revision, the revisions
recorded as healthy, what the operator reports (`spec.version`, `status.version`, phase,
conditions, `inProgressOperations`), each pod with the version it joined the cluster
with, Kibana, and one line that says what to do next.

## App control

The demo app is changed only through its Helm release.

| Target | What it does |
| --- | --- |
| `make helm-app-stop` | `helm upgrade search-demo --set replicas=0` and waits for the pod to go |
| `make helm-app-start` | Installs the release again with one replica. Reads Elasticsearch's CA and the app password again, so it also repairs the app after the stack was reinstalled |
| `make helm-traffic-peak`, `-offpeak`, `-pause` | `helm upgrade search-demo --set traffic.mode=…` and waits until the app reports the mode. The app re-reads a mounted ConfigMap, which took between 0 and 84 seconds |
| `make helm-app-report` | Error rate of the app since the upgrade preflight |

The app image is imported into the k3d nodes, not pulled from a registry. The kubelet
removes unused images when a node's disk passes 85 % (see [Disk](#disk)), and the app's
image is unused while the app is stopped. That happened in one run: the app could not
start again because its image was gone from the node. `make helm-app-start` therefore
checks every node and imports the image again where it is missing.

## Rolling back

There are two ways back, and which one applies depends on one fact: whether any
Elasticsearch node has started on the newer version.

### `make helm-rollback`: put the previous manifests back

`helm rollback eck-stack <revision>` returns the release to the last revision that was
recorded as healthy. It undoes a change the operator could not roll out (an image that
does not exist, a broken Kibana setting) and any change that does not move Elasticsearch
to a newer version.

It cannot undo a version upgrade once a node has started on the newer version. That node
has rewritten its data directory and the cluster state in the new format, and the older
software does not start on them. Helm can put the old manifest back, but not the old
data. So the target checks first and refuses:

```
helm rollback refused.
  Revision 7 of eck-stack holds Elasticsearch 8.19.26, but these nodes already
  started on a newer version:
      es01-es-data-0 9.4.10
      …
  The way back is a restore: make helm-rollback-restore reinstalls 8.19.26
  and restores pre-upgrade-8.19.26-to-9.4.10-20261220t201256z from MinIO.
```

The check looks at the members the cluster reports and at every pod whose Elasticsearch
container has started, because a node can rewrite its data before it joins.

Steps: `rollback-check` (`make helm-rollback-check`), `helm-rollback` (`make
helm-rollback-apply`), `recover-elasticsearch`, `recover-kibana`, `verify`, `history`.

Which revision: `ROLLBACK_REVISION` if set; otherwise the newest revision older than the
current one in `generated/helm/good_revisions.tsv`. A revision is written there before
every change to the release, if the stack is healthy at that moment, and after every
verification that passes. A revision that was never healthy (a failed upgrade, a failed
rollback) is never chosen.

Two things about ECK that this path had to handle:

- The operator's admission webhooks refuse any lower `spec.version`, for Elasticsearch
  ("Downgrades are not supported") and for Kibana ("Version downgrades are not
  supported"), even when no pod has moved. `helm/values/eck-stack.yaml` therefore sets
  the annotation `eck.k8s.elastic.co/disable-downgrade-validation: "true"` on both
  resources. It has to be in the revision Helm rolls back *to*, so it is part of the
  first install. Without it on Kibana, `helm rollback` put Elasticsearch back, was
  refused on Kibana and left the release `failed` and half rolled back; the check now
  refuses a target revision that lacks the annotation and says how to apply the old
  version with the current values instead.
- With the webhook check switched off, nothing in the cluster stops a downgrade.
  `helm rollback` typed by hand skips the check in `make helm-rollback`. Use the target.

### `make helm-rollback-restore`: reinstall and restore

When nodes already run the newer version, the way back is the pre-upgrade snapshot.

| Flow step | What it does | By hand |
| --- | --- | --- |
| `restore-check` | Finds the version to return to and the pre-upgrade snapshot (from `generated/helm/upgrade.env`, or `RESTORE_VERSION` and `SNAPSHOT_NAME`), checks the snapshot is SUCCESS and that its document baseline exists | `make helm-restore-check` |
| `app-stop` | Stops the app if it is running | `make helm-app-stop` |
| `stack-remove` | `helm uninstall eck-stack`, then waits until the operator has deleted the pods and the data volumes. MinIO and its volume are another release and stay | `make helm-stack-remove` |
| `stack-install` | Installs `eck-stack` at the old version without Kibana | `make helm-stack-apply HELM_ES_VERSION=… HELM_KB_VERSION=… HELM_STACK_KIBANA=0` |
| `start-elasticsearch` | Waits for an empty six-node cluster | `make helm-stack-wait-es` |
| `snapshot-repo` | Registers the `minio-s3` repository again on the retained MinIO data | `make helm-snapshot-setup` |
| `restore` | Restores the snapshot through the API: every index that is not a system index, the cluster state and the Kibana feature state. Refuses while a Kibana resource exists | `make helm-restore-snapshot` |
| `verify-restore` | Document counts must equal the snapshot's baseline, index by index | `make helm-restore-verify` |
| `start-kibana` | `helm upgrade eck-stack` with the full values, which adds Kibana back on the restored saved objects | `make helm-stack` |
| `app-start` | Upgrades the app's release with the new cluster's CA and starts it; checks that the app's copy of the CA matches the cluster's | `make helm-app-start` |
| `verify`, `access`, `history` | Checks through ingress, writes the access table again, records the history | `make helm-verify`, `make helm-creds`, `make helm-history` |

It asks you to type `restore` first; `FORCE=1` or `GATED_YES=1` skips the prompt, and
without a terminal it refuses unless one of them is set.

What a restore costs: everything written after the snapshot is lost, the cluster is down
from the uninstall until the restore is green (about two and a half minutes here, with
little data), and the `eck-stack` history starts again at revision 1.

**New CA and password.** The operator creates the HTTP CA and the `elastic` password
with the cluster, so a reinstalled stack has new ones. The scripts read the password
from the cluster on every call. The demo app holds a copy of the CA in its own release,
which is stale after the reinstall; the `app-start` step installs the release again
with the CA the cluster has now and fails if the two do not match afterwards. The app's
own user and password come from the `eck-stack` values and do not change. `make
helm-creds` prints the new `elastic` password.

**What is restored, and how.** A snapshot taken by this path holds the workload indices
and data streams, the cluster state, and four feature states (`kibana`, `security`,
`inference_plugin`, `tasks`), which is where the system indices are. The restore treats
each part differently:

- Workload indices and data streams are restored by name (`*,-.*`).
- The cluster state (`include_global_state`) brings back index templates and the ILM
  and SLM policies.
- Kibana's system indices are restored as the `kibana` feature state: 13 indices here,
  the `.kibana*` ones and also `.apm-agent-configuration`, `.apm-custom-link` and
  `.ds-.workflows-events-*`. System indices cannot be restored by name, and restoring a
  feature state replaces whatever that feature has in the cluster. So the stack is installed without Kibana first
  (`HELM_STACK_KIBANA=0`), the restore step refuses while a Kibana resource exists, and
  Kibana is added back afterwards, on the restored saved objects. The step checks by
  name that every system index the snapshot lists for Kibana exists after the restore.
- The other feature states (`security`, `inference_plugin`, `tasks`) are left out on
  purpose. They hold tokens, keys and task results of the cluster that was removed; the
  users and roles of this path come from the Helm release.

## Scenarios

Each scenario is one make target that runs start to finish, writes one run with
`kind=scenario` to the flow events, and leaves the cluster healthy.

| Target | What it does | Ends on | Run ends |
| --- | --- | --- | --- |
| `make helm-scenario-app-stopped` | Stops the app, snapshots, upgrades, verifies with exact document counts, starts the app | the next version | `ok` |
| `make helm-scenario-live-traffic` | Upgrades while the app sends peak traffic; reports the error rate before and during; fails if it is above `APP_MAX_FAIL_PCT` | the next version | `ok` |
| `make helm-scenario-bad-tag` | Upgrades to an image tag that does not exist; shows the image check would have caught it, that the operator stops at the first node and that the cluster still serves on the old version; recovers with `helm rollback` | the same version | `rolled-back` |
| `make helm-scenario-restore-rollback` | A full upgrade is declared broken; shows `helm rollback` is refused; recovers with `helm-rollback-restore` | the same version | `rolled-back` |
| `make helm-scenario-kibana-fail` | Adds a setting Kibana does not know through the Helm values; shows Elasticsearch is untouched and the old Kibana pod keeps serving; recovers with `helm rollback` | the same version | `rolled-back` |

A step a scenario expects to fail is recorded as `failed` in the flow events and the run
continues; the terminal shows "failed as the scenario intends".

**Versions.** Elasticsearch only moves forward, so every scenario starts from whatever
version the cluster runs and asks the catalog for the next step (`TARGET_VERSION`
overrides it). `app-stopped` and `live-traffic` leave the cluster one version further
on. `restore-rollback` needs a next version but ends on the one it started from.
`bad-tag` uses the next version when there is one; on the last version of the catalog it
keeps the version and only breaks the image tag, which shows the same failure and the
same recovery. `kibana-fail` changes no version and runs anywhere.

When the catalog has no newer version (after 9.6.0 today), `app-stopped`, `live-traffic`
and `restore-rollback` say "No further version is available", change nothing and exit;
`make helm-upgrade` and `make helm-patch` stop at their first step with the catalog's
message. `make helm-teardown FORCE=1 && make helm-up` goes back to the baseline in about
four minutes.

Settings: `SCENARIO_TRAFFIC` (`peak`) is the traffic during the live-traffic, bad-tag and
kibana-fail scenarios. `BAD_ES_IMAGE` replaces the missing image. `KIBANA_BREAK=image`
breaks Kibana with a missing image tag instead of a setting.

## Run files

Every upgrade, rollback, restore and scenario run has a directory
`generated/helm/runs/<run id>/`:

| File | Content |
| --- | --- |
| `steps.tsv` | Step, result, duration and one-line detail |
| `nodes-before.txt`, `nodes-after.txt` | Node table before and after |
| `docs-before.json`, `docs-after.json` | Document count per workload index |
| `roll-elasticsearch.order.tsv` | Node, from, to, down at, up at, seconds, was it the elected master |
| `es-status.jsonl` | The operator's status each time it changed: phase, health, conditions, `inProgressOperations`, and Kibana |
| `es-status-raw.jsonl` | The same moments with `.status` exactly as the API returns it |
| `app-stats-*.json`, `app-report-*.json` | The app's counters and the error rate between two of them |
| `deprecations.json`, `helm-history.txt` | Deprecation API answer; `helm history` at the end |

`make helm-teardown` deletes `generated/helm/`, including these.

## Layout

```
helm/
  k3d-cluster.yaml            k3d config for eck-helm
  values/
    ingress-nginx.yaml        values for the ingress-nginx chart
    eck-operator.yaml         values for the eck-operator chart
    eck-stack.yaml            the desired state of es01 and kb01
  charts/
    minio/                    local chart: MinIO, TLS secret, retained PVC, bucket job, ingresses
    search-demo/              local chart: demo app, its config and secrets, ingress
scripts/helm/
  lib.sh                      names, pins, paths and helpers shared by every stage
  up.sh                       runs the stages and emits the flow events
  preflight.sh cluster.sh ingress.sh operator.sh minio.sh stack.sh
  seed.sh app_build.sh app.sh snapshot.sh verify.sh
  status.sh access.sh teardown.sh lint.sh
  upgrade.sh                  helm-patch, helm-upgrade and their steps
  rollback.sh                 helm-rollback and its check
  restore.sh                  helm-rollback-restore and its steps
  scenario.sh                 the five scenarios
  upgrade_status.sh           helm-upgrade-status
  prune_images.sh             helm-prune-images
  plans.sh                    every step once: title, explanation, actor, command
  runner.sh                   runs a plan step by step, with gates and flow events
  roll.sh                     follows the operator pod by pod
mk/helm.mk                    the helm-* make targets
generated/helm/               runtime state, gitignored
  runtime.env                 host IP and URLs
  upgrade.env  restore.env    plan and state of the last upgrade and restore
  good_revisions.tsv          eck-stack revisions recorded as healthy
  runs/<run id>/              files of each upgrade, rollback, restore and scenario run
  snapshots/                  document counts recorded with each pre-upgrade snapshot
  charts/                     the pinned charts, downloaded once
  certs/                      demo CA and MinIO server certificate
  values/                     values computed at run time (hosts, versions, credentials)
  minio-credentials.env  search_demo_es_password
  baseline_snapshot  last_snapshot  access.txt  urls.txt
```

## How the pieces fit

**One writer.** Every object the path creates belongs to one of the five releases.
`kubectl` is used to read and wait only. Everything that is not a Kubernetes object
(index templates, seed indices, the snapshot repository, the SLM policy, snapshots) goes
through the Elasticsearch API, as it does on the GitOps path.

**Context.** Every `helm` and `kubectl` call passes `k3d-eck-helm` explicitly. The
cluster is created with `switchCurrentContext: false`, so your current kube context is
left alone.

**Charts.** Each pinned chart is fetched once with `helm pull --repo … --version …`
into `generated/helm/charts/` and installed from that file. Nothing depends on the
`helm repo` entries on your machine.

**Values.** `helm/values/eck-stack.yaml` holds what a person reviews: topology,
resources, node roles, ingress behaviour, the S3 client settings. Values that depend on
the machine or are secret (hostnames, the stack version, MinIO keys, the app password)
are written to `generated/helm/values/*.json` and passed as a second values file.

**Supporting secrets for the stack.** The MinIO keystore secret, the MinIO CA and the
demo app's Elasticsearch user and role are rendered by the `eck-stack` release itself
through the chart's `extraObjects`. The app user is a file-realm user declared under
`eck-elasticsearch.auth`, so it exists as soon as Elasticsearch starts and needs no API
call.

**MinIO TLS.** A demo CA and server certificate are generated with openssl and handed to
the MinIO chart. Elasticsearch trusts the CA through an init container that builds a JVM
truststore. The snapshot bucket is created by a Job named after the release revision, so
each `helm upgrade` can create a fresh one without touching an immutable Job.

**Ingress.** Elasticsearch and Kibana use the `ingress` values of the `eck-stack`
subcharts, with the same class, annotations and hostnames as the GitOps path's
`charts/eck-stack/templates/ingress.yaml`. The result is two Ingress objects (`es01` and
`kb01`) instead of one.

**Waiting.** `helm upgrade` of `eck-stack` returns in a few seconds because the operator
does the real work afterwards. `helm-stack-wait-es` and `helm-stack-wait-kb` poll the
resource status until the phase is `Ready`, health is green, every node reports the
desired version and the operator has observed the latest generation
(`status.observedGeneration` must be present and equal to `metadata.generation`; a
status without it counts as not reconciled). They also watch
the pods and the cluster's member list, which is how they report each node going down
and rejoining and how they notice a pod that cannot start.

**Interrupted Helm operations.** A `helm upgrade` that was killed leaves its release in
`pending-upgrade`, which blocks every later operation. Before each install or upgrade
the scripts check for that and roll the release back to the newest revision whose
status is `deployed`, which is the one that was running. They do not use `helm rollback`
without a revision: that returns to the revision before the stuck one, which can be a
failed upgrade.

**Lost state.** If `generated/helm/` is deleted while the cluster is running, the next
stage run restores the MinIO credentials, the certificates and the app password from the
cluster's secrets instead of generating new ones. `make helm-snapshot` and the other
API targets create the directory again when they need it. What cannot be recovered is
the record of the lifecycle: `upgrade.env`, `good_revisions.tsv` and the run files.
Without them `make helm-rollback` falls back to the newest superseded revision in
`helm history` (or to `ROLLBACK_REVISION`), and `make helm-rollback-restore` needs
`RESTORE_VERSION` and `SNAPSHOT_NAME` (`make helm-snapshot-list` shows the snapshots)
and says so.

## Helm 3 and Helm 4

Preflight accepts Helm 3.2 or later and Helm 4, and prints the version and binary in
use. The scripts avoid flags that exist in only one of them.

Helm 4 applies server-side by default. Elastic documents a field-ownership conflict
between Helm 4 and ECK 3.0 to 3.5 that needs `--force-conflicts`. This path pins the
3.6.0 operator, and a plain `helm upgrade` of `eck-stack` works without that flag; see
the managed fields with:

```bash
kubectl --context k3d-eck-helm -n elastic-stack get elasticsearch es01 \
  --show-managed-fields -o jsonpath='{range .metadata.managedFields[*]}{.manager}{"\t"}{.operation}{"\n"}{end}'
```

## Flow events

`make helm-up` and `make helm-teardown` write to `generated/flow/events.jsonl` using
`scripts/lib/flow_events.sh`, with flow name `helm`. A bootstrap run has one `run.start`
carrying the full plan (every step has an `explain`), a `step.start` and `step.end` for
each step, and a `run.end`. When a step fails, the remaining steps are recorded as
`skipped` and the run ends as `failed`. Names follow [`docs/flow/CONTRACT.md`](../flow/CONTRACT.md) (served by the [flow bridge](../flow/README.md)).

The upgrade lifecycle writes the same way:

| Target | `kind` | Run ends as |
| --- | --- | --- |
| `helm-patch`, `helm-patch-gated` | `patch` | `ok` or `failed` |
| `helm-upgrade`, `helm-upgrade-gated` | `upgrade` | `ok` or `failed` |
| `helm-rollback` | `rollback` | `ok`, or `failed` when the rollback is refused |
| `helm-rollback-restore` | `rollback` | `ok` or `failed` |
| `helm-scenario-…` | `scenario`, with `scenario=<name>` | `ok`, `rolled-back` or `failed` |

`run.start` carries `from`, `to` and the plan. A scenario is one run that contains the
upgrade, rollback and restore steps it uses. While the operator rolls the nodes, the
`roll-elasticsearch` step gets one `note` per event with `actor=eck-operator` and
`target=<pod>`:

```
es01-es-data-2 going down (was on 8.19.26)
es01-es-data-2 rejoined the cluster on 9.4.10
es01-es-master-1 going down (was on 8.19.26, the elected master)
kb01-kb-5f4cb84966-z922h ready on 9.4.10
es01-es-data-2 cannot start: ImagePullBackOff (image elasticsearch/elasticsearch:9.5.8-does-not-exist)
```

"Rejoined" means the new pod is ready and Elasticsearch lists the node as a member, with
the version the cluster reports for it. A step that is run by hand outside a run (for
example `make helm-stack-wait-es`) prints the same lines and writes no events.

## Differences from the GitOps path

- ingress-nginx comes from the official chart (controller 1.15.1) instead of a raw
  manifest.
- The demo app's Elasticsearch user is a file-realm user owned by the `eck-stack`
  release, not a native user created through the API.
- MinIO credentials are generated when `.env` still has the `replace-with-*`
  placeholders.
- Bootstrap does not start an enterprise trial licence and does not run a restore drill.
- The SLM policy is named `eck-helm-critical`.
- The GitOps `make teardown` removes the whole `generated/` directory, which includes
  `generated/helm/`. Run `make helm-teardown` first if both have been used.
- Changing `HOST_IP` changes every hostname; tear down and run `make helm-up` again.
