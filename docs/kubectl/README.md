# kubectl path

The kubectl path builds the same demo stack as the [Helm path](../helm/README.md) (and the [GitOps path](../../README.md#gitops-path-details)), with `kubectl apply` of
plain YAML files as the only thing that writes to Kubernetes. There is no Helm, no Argo
CD and no Gitea: the desired state is the manifests in `kubectl/manifests/`, and a change
reaches the cluster when someone applies them. See also the [ECE path](../ece/README.md) and [Elastic Orchestrator Flow](../flow/README.md).

```bash
cp .env.example .env        # once
make kubectl-up             # about 4 minutes from no cluster (3m55s–3m57s)
make kubectl-status
make kubectl-patch          # 8.19.5 → 8.19.26, about 12 minutes (11m47s)
make kubectl-upgrade        # 8.19.26 → 9.4.10 → 9.5.8, about 12–14 minutes each
make kubectl-teardown
```

`make kubectl-up` ends with a table of URLs and credentials. Everything it generates
lives under `generated/kubectl/`.

Contents: [what it builds](#what-it-builds), [manifests](#manifests),
[applied revisions](#applied-revisions), [targets](#targets), [upgrading](#upgrading),
[snapshots](#snapshots), [rolling back](#rolling-back), [scenarios](#scenarios),
[app control](#app-control), [layout](#layout), [flow events](#flow-events),
[differences from the Helm path](#differences-from-the-helm-path).

## What it builds

| Piece | Namespace | Applied from | Pin |
| --- | --- | --- | --- |
| Ingress controller | `ingress-nginx` | the project's static manifest, downloaded once | controller 1.15.1 |
| ECK operator | `elastic-system` | Elastic's `crds.yaml` and `operator.yaml`, downloaded once | 3.6.0 |
| MinIO (snapshot store) | `minio` | `kubectl/manifests/minio/` | in git |
| Elasticsearch `es01` and Kibana `kb01` | `elastic-stack` | `kubectl/manifests/stack/` | in git |
| Demo app | `search-demo` | `kubectl/manifests/search-demo/` | in git |

The k3d cluster is `eck-kubectl` (kube context `k3d-eck-kubectl`): one server, three
agents, traefik disabled, host ports 80 and 443 on the load balancer. Every `kubectl`
call passes that context explicitly and the cluster is created without switching your
current context.

Elasticsearch is the same as on the Helm path: three dedicated masters and three
data+ingest nodes, starting at the `config/versions.yaml` baseline, with client traffic
going to the data nodes only. Hostnames are the same too (`es01`, `kb01`, `minio`, `s3`
and `search` under `<HOST_IP_DASHED>.sslip.io`).

All three paths publish host ports 80 and 443, so only one cluster runs at a time.
`make kubectl-up` refuses to start while `eck-gitops` or `eck-helm` exists, and `make up`
and `make helm-up` refuse while `eck-kubectl` exists.

What is demo-grade about the Helm path's topology (single replicas, `local-path`
volumes, unverified TLS behind ingress) applies here unchanged; see
[docs/helm/README.md](../helm/README.md#what-is-demo-grade-about-it).

## Manifests

The files in `kubectl/manifests/` are ordinary Kubernetes YAML with a few
`${UPPER_CASE}` placeholders for what depends on the machine or the moment: hostnames,
the stack version, image names. `scripts/kubectl/render.py` fills them in and writes the
result to `generated/kubectl/manifests/<component>/`; those are the files that are
applied. A placeholder without a value is an error, never an empty string.

```bash
make kubectl-template     # print the manifests with sample values; needs no cluster
make kubectl-lint         # parse them with kubectl, check the scripts
make kubectl-diff         # kubectl diff of the stack against the cluster; changes nothing
make kubectl-diff KUBECTL_ES_VERSION=8.19.26 KUBECTL_KB_VERSION=8.19.26   # preview an upgrade
```

**Secrets are not in the manifests.** The MinIO credentials, the MinIO TLS key, the S3
keys for Elasticsearch and the demo app's password are created with
`kubectl create secret … --dry-run=client -o yaml | kubectl apply -f -`, with the values
read from files so that they do not show up in the process list. Nothing secret is
written under `generated/kubectl/manifests/` or into the saved revisions.

**What `kubectl apply` does not do.** Two things the scripts do around it:

- It never deletes an object that is no longer in the files. Leaving Kibana out
  (`KUBECTL_STACK_KIBANA=0`, used by the restore) therefore takes an explicit
  `kubectl delete`, and removing the stack is `kubectl delete -f` of the same files.
- It does not wait. `kubectl apply` returns as soon as the API server has stored the
  object; the operator does the work afterwards. `make kubectl-stack-wait-es` and
  `make kubectl-stack-wait-kb` follow the operator and report each node going down and
  rejoining, as on the Helm path.

The operator's CRDs are applied with `--server-side --force-conflicts`: they are too
large for the annotation client-side apply keeps.

## Applied revisions

Helm keeps a history of every release; kubectl keeps nothing. So every apply of the
stack manifests is saved:

```
generated/kubectl/applied/003/     the files that were applied, and meta.env
generated/kubectl/applied.tsv      one line per apply: revision, time, result, versions, why
generated/kubectl/good_revisions.tsv   revisions that were seen healthy
```

```
$ make kubectl-history
  REVISION  APPLIED              RESULT             ELASTICSEARCH                            KIBANA   DESCRIPTION
  1         2026-12-21T16:16:52  healthy            8.19.5                                   8.19.5   apply Elasticsearch 8.19.5, Kibana 8.19.5
  2         2026-12-21T16:19:26  applied            8.19.26 (image :8.19.26-does-not-exist)  8.19.5   upgrade 8.19.5 → 8.19.26: Elasticsearch
  3         2026-12-21T16:21:29  healthy            8.19.5                                   8.19.5   rollback to revision 1 (Elasticsearch 8.19.5)
  4         2026-12-21T16:22:56  applied            8.19.26                                  8.19.5   patch 8.19.5 → 8.19.26: Elasticsearch
  5         2026-12-21T16:33:00  healthy (current)  8.19.26                                  8.19.26  patch 8.19.5 → 8.19.26: Kibana
```

`RESULT` is `applied`, `rejected` (the API server or the operator's webhook refused it)
or `removed` (the stack was deleted). `healthy` marks a revision that was seen green
with the operator caught up, recorded just before the next change and after every
verification that passes. Only those are rollback targets.

A rollback is `kubectl apply -f generated/kubectl/applied/<revision>/`, recorded as a
new revision. That works because client-side apply removes a field that was in the last
applied files and is missing from the new ones, which is also why the scenarios inject
their faults into the rendered files (`kubectl patch --local`) and never with
`kubectl edit` or `kubectl patch` against the cluster.

## Targets

| Target | What it does |
| --- | --- |
| `make kubectl-up` | Runs every stage below in order and prints the access table |
| `make kubectl-teardown` | Deletes the `eck-kubectl` cluster and `generated/kubectl/`. Asks first; `FORCE=1` skips the prompt. Without a terminal it refuses unless `FORCE=1` is set |
| `make kubectl-status` | Workloads, applied revisions, Elasticsearch and Kibana health, node versions and roles, snapshots |
| `make kubectl-patch`, `make kubectl-upgrade` | Upgrade to the latest patch, or to the next version the catalog allows ([Upgrading](#upgrading)) |
| `make kubectl-snapshot` | Takes a snapshot now and waits for SUCCESS ([Snapshots](#snapshots)) |
| `make kubectl-rollback`, `make kubectl-rollback-restore` | The two ways back ([Rolling back](#rolling-back)) |
| `make kubectl-scenario-…` | Five rehearsals of upgrades that go well and badly ([Scenarios](#scenarios)) |
| `make kubectl-diff` | `kubectl diff` of the stack manifests against the cluster |
| `make kubectl-history` | The applied revisions and the node table |
| `make kubectl-verify` | Read-only checks through ingress; fails if anything is off |
| `make kubectl-creds`, `make kubectl-urls` | URLs with and without credentials |
| `make kubectl-lint`, `make kubectl-template` | Check and print the manifests without a cluster |
| `make kubectl-prune-images` | Removes unused images from the k3d nodes; each upgrade leaves the old version's images behind |

Stages, in the order `make kubectl-up` runs them. Each one can be run alone and again.

| Target | Flow step | What it does |
| --- | --- | --- |
| `kubectl-preflight` | `preflight` | Tools, Docker memory, ports, no other path's cluster; writes `generated/kubectl/runtime.env` |
| `kubectl-cluster` | `cluster` | Creates the k3d cluster, or starts it if it is stopped |
| `kubectl-ingress` | `ingress` | `kubectl apply` of the ingress-nginx manifest |
| `kubectl-operator` | `operator` | `kubectl apply` of the ECK CRDs, then of the operator |
| `kubectl-minio` | `minio` | `kubectl apply` of MinIO with TLS, a PVC and the snapshot bucket Job |
| `kubectl-stack-apply` | `kubectl-apply` | `kubectl apply` of the stack manifests; returns as soon as kubectl does |
| `kubectl-stack-wait-es` | `roll-elasticsearch` | Follows the operator until `es01` is green with six nodes on the desired version |
| `kubectl-stack-wait-kb` | `roll-kibana` | Waits until `kb01` is available |
| `kubectl-seed` | `seed` | ILM policies, index templates, the orders index and the logs data stream |
| `kubectl-app-build` | `app-build` | Builds the `search-demo` image and imports it into the cluster |
| `kubectl-app` | `app-start` | `kubectl apply` of the demo app |
| `kubectl-snapshot-setup` | `snapshot-repo` | Registers the `minio-s3` repository and the SLM policy |
| `kubectl-snapshot-baseline` | `snapshot` | Takes the baseline snapshot, or reuses the one for this version |
| `kubectl-verify` | `verify` | Checks the result through ingress |
| `kubectl-creds` | `access` | Prints and saves the access table |

`kubectl-stack` runs the apply and both waits. `kubectl-snapshot`, `kubectl-snapshot-verify` and
`kubectl-snapshot-list` take, check and list snapshots by hand.

### Settings

Settings live in `.env`; `.env.example` lists the ones of this path. Because the
`Makefile` includes `.env`, pass a one-off value as a make argument.

| Setting | Default | Meaning |
| --- | --- | --- |
| `KUBECTL_ECK_VERSION` | `3.6.0` | ECK operator manifests to download and apply |
| `KUBECTL_INGRESS_NGINX_VERSION` | `1.15.1` | ingress-nginx controller manifest |
| `KUBECTL_ES_VERSION`, `KUBECTL_KB_VERSION` | unset | Stack version to apply. Unset: a new cluster starts at the catalog baseline, a running one keeps what its resources ask for, so a second `make kubectl-up` never rolls the cluster back |
| `KUBECTL_STACK_KIBANA` | `1` | `0` applies the stack without Kibana and deletes Kibana if it exists |
| `KUBECTL_APP_REPLICAS` | `1` | Replicas of the demo app when installing or starting |
| `KUBECTL_TRAFFIC_MODE` | unset | `peak`, `offpeak` or `pause` for the demo app |
| `KUBECTL_STACK_TIMEOUT` | `1500` | Seconds to wait for Elasticsearch and Kibana |
| `KUBECTL_SLM_POLICY` | `eck-kubectl-critical` | Name of the SLM policy |
| `KUBECTL_ROLL_STALL_SECONDS` | `60` | Seconds a pod may fail to start before a rollout is reported as stuck |
| `KUBECTL_RESTORE_TIMEOUT` | `900` | Seconds to wait for a snapshot restore |
| `TARGET_VERSION`, `APP_DURING_UPGRADE`, `APP_MAX_FAIL_PCT`, `GATED_YES`, `ROLLBACK_REVISION`, `RESTORE_VERSION`, `SNAPSHOT_NAME`, `SCENARIO_TRAFFIC`, `KIBANA_BREAK` | as on the Helm path | Same meaning as in [docs/helm/README.md](../helm/README.md#settings) |
| `BAD_ES_IMAGE` | `<repository>:<target>-does-not-exist` | Image the bad-tag scenario applies |

## Upgrading

An upgrade is two `kubectl apply` commands on the same directory: one that changes
`spec.version` of Elasticsearch, and, once every node runs the new version, one that
changes `spec.version` of Kibana. The operator does the rest. Everything around those
commands is a script behind a make target, so the sequence runs as one command or one
step at a time.

```bash
make kubectl-patch                          # latest patch of the current minor: 8.19.5 → 8.19.26
make kubectl-upgrade                        # next step the catalog allows:      8.19.26 → 9.4.10
make kubectl-upgrade TARGET_VERSION=9.5.8   # a version you choose; the catalog must allow the step
make kubectl-upgrade-gated                  # the same sequence, stopping before each step
make kubectl-patch-gated                    # the same, for a patch
make kubectl-upgrade-status                 # where an upgrade stands
```

The version path comes from `config/versions.yaml` through `scripts/version_catalog.py`,
as on the other paths.

| # | Flow step | What it does | By hand |
| --- | --- | --- | --- |
| 1 | `resolve` | Reads the version the nodes run, picks the target, validates the step against the catalog, writes the plan to `generated/kubectl/upgrade.env` | `make kubectl-upgrade-plan` (`UPGRADE_MODE=patch` for a patch) |
| 2 | `images` | Asks the registry whether the Elasticsearch and Kibana images of the target exist | `make kubectl-upgrade-images` |
| 3 | `preflight` | Both resources ask for the current version, `es01` Ready and green, every node on one version, Kibana available, snapshot repository verified by every node, disk below the low watermark, deprecations | `make kubectl-upgrade-preflight` |
| 4 | `traffic` or `app-stop` | Sets the app's traffic for the upgrade, or stops the app | `make kubectl-traffic-offpeak`, `make kubectl-app-stop` |
| 5 | `snapshot` | Records the document count of every workload index, then takes `pre-upgrade-<from>-to-<to>-<time>` and waits for SUCCESS | `make kubectl-upgrade-snapshot` |
| 6 | `kubectl-apply` | Shows `kubectl diff`, then `kubectl apply -f` with the new Elasticsearch version. Kibana stays on the old one. Returns in a few seconds | `make kubectl-upgrade-apply` |
| 7 | `roll-elasticsearch` | Follows the operator node by node until all six nodes run the target and the cluster is green | `make kubectl-stack-wait-es` |
| 8 | `kubectl-apply-kibana` | `kubectl apply -f` again, now with the new Kibana version. Refuses while any node is still on the old version | `make kubectl-upgrade-apply-kibana` |
| 9 | `roll-kibana` | Waits until Kibana is available on the target | `make kubectl-stack-wait-kb` |
| 10 | `verify` | Every node on the target, health green, Kibana on the target, document counts against the pre-upgrade counts, an index and search smoke test, then `make kubectl-verify` | `make kubectl-upgrade-verify` |
| 11 | `traffic-report` | App error rate between the preflight and now | `make kubectl-app-report` |
| 12 | `traffic-restore` or `app-start` | Puts the app back as it was | `make kubectl-traffic-peak`, `make kubectl-app-start` |
| 13 | `history` | The applied revisions and the node table, saved with the run | `make kubectl-history` |

**Why two applies.** Kibana migrates its saved objects when it starts on a new version,
and the older Kibana refuses to start on them afterwards ("The .kibana_8.19.26 alias
refers to a newer version of Kibana"). The operator holds Kibana back until
Elasticsearch is done only when the minor or major version changes. Within a minor it
starts the new Kibana at once. In the first run of the bad-tag scenario on this path
both versions were applied together for 8.19.5 → 8.19.26: the Elasticsearch roll stopped
at the first node as intended, Kibana 8.19.26 started meanwhile and migrated, and after
the rollback Kibana 8.19.5 stayed in `CrashLoopBackOff`. Applying Elasticsearch first and
Kibana second keeps a failed Elasticsearch roll reversible for every kind of upgrade.
The revision in between (new Elasticsearch, old Kibana) is recorded but never chosen as
a rollback target.

What the operator does during the roll (order, timing, availability, conditions) is the
same as on the Helm path and is described in
[docs/helm/README.md](../helm/README.md#what-the-operator-does). Across the five recorded
upgrades here (8.19.5 → 8.19.26 → 9.4.10 → 9.5.8) the six nodes took 10m01s to 11m10s in
the same order — `data-2`, `data-1`, `data-0`, then `master-2`, `master-1`, `master-0`,
between 95 and 148 seconds each — and Kibana took 45 to 69 seconds within a major and
2m45s across 8.x → 9.x.

## Snapshots

Snapshots go to MinIO through the Elasticsearch API; `make` runs the calls an engineer
would run by hand.

| Target | What it does |
| --- | --- |
| `make kubectl-snapshot` | Takes a snapshot now and waits for SUCCESS (`SNAPSHOT_NAME` optional) |
| `make kubectl-snapshot-list` | Lists the snapshots in the repository |
| `make kubectl-snapshot-verify` | Checks a snapshot is SUCCESS (`SNAPSHOT_NAME`, default the latest) |
| `make kubectl-snapshot-baseline` | The baseline taken by `make kubectl-up` (`FORCE_SNAPSHOT=1` takes a new one) |
| `make kubectl-upgrade-snapshot` | The pre-upgrade snapshot of a planned upgrade, with the document counts it is checked against later |

Every upgrade and every scenario that upgrades takes its own pre-upgrade snapshot
before the first `kubectl apply`; that snapshot is what `make kubectl-rollback-restore`
restores. To do an upgrade by hand with a snapshot of your own:

```bash
make kubectl-snapshot SNAPSHOT_NAME=before-my-change
make kubectl-diff KUBECTL_ES_VERSION=8.19.26
make kubectl-stack-apply KUBECTL_ES_VERSION=8.19.26      # Kibana keeps its version
make kubectl-stack-wait-es
make kubectl-stack-apply KUBECTL_ES_VERSION=8.19.26 KUBECTL_KB_VERSION=8.19.26
make kubectl-stack-wait-kb
make kubectl-verify
```

## Rolling back

There are two ways back, and which one applies depends on whether a newer version has
already started.

### `make kubectl-rollback`: apply the previous manifests

Applies the saved files of the last revision that was recorded as healthy
(`ROLLBACK_REVISION` chooses another). It undoes a change the operator could not roll
out, such as an image that does not exist or a broken Kibana setting.

It is refused in two cases, because kubectl can put an old manifest back but not old
data:

- **An Elasticsearch node has started on a newer version.** The node has rewritten its
  data directory and the cluster state. The check looks at the cluster's members and at
  every pod whose Elasticsearch container has started.
- **A newer Kibana has migrated the saved objects.** Read from the `.kibana_<version>`
  aliases in Elasticsearch. The message says how to keep Kibana on the newer version
  and roll back only Elasticsearch.

```
Rollback refused.
  Revision 3 holds Elasticsearch 8.19.5, but these nodes already
  started on a newer version:
      es01-es-data-0 8.19.26
      …
  The way back is a restore: make kubectl-rollback-restore reinstalls 8.19.5
  and restores pre-upgrade-8.19.5-to-8.19.26-20261221t162250z from MinIO.
```

Steps: `rollback-check` (`make kubectl-rollback-check`), `kubectl-rollback`
(`make kubectl-rollback-apply`), `recover-elasticsearch`, `recover-kibana`, `verify`,
`history`.

The operator's admission webhooks refuse any lower `spec.version` unless the resource
carries `eck.k8s.elastic.co/disable-downgrade-validation: "true"`. Both manifests in
`kubectl/manifests/stack/` have it, `make kubectl-lint` checks that, and the rollback
check refuses a saved revision that would lower a version without it. With the webhook check off, nothing in the
cluster stops a downgrade: `kubectl apply` of an old file typed by hand skips the checks
in `make kubectl-rollback`. Use the target.

### `make kubectl-rollback-restore`: reinstall and restore

When nodes already run the newer version, the way back is the pre-upgrade snapshot.

| Flow step | What it does | By hand |
| --- | --- | --- |
| `restore-check` | Finds the version to return to and the pre-upgrade snapshot (from `generated/kubectl/upgrade.env`, or `RESTORE_VERSION` and `SNAPSHOT_NAME`) and checks the snapshot is SUCCESS | `make kubectl-restore-check` |
| `app-stop` | Stops the app if it is running | `make kubectl-app-stop` |
| `stack-remove` | `kubectl delete -f` of the Elasticsearch and Kibana manifests, then waits until the pods and the data volumes are gone. MinIO and its volume stay | `make kubectl-stack-remove` |
| `stack-install` | `kubectl apply` of the old version without Kibana | `make kubectl-stack-apply KUBECTL_ES_VERSION=… KUBECTL_KB_VERSION=… KUBECTL_STACK_KIBANA=0` |
| `start-elasticsearch` | Waits for an empty six-node cluster | `make kubectl-stack-wait-es` |
| `snapshot-repo` | Registers the `minio-s3` repository again on the retained MinIO data | `make kubectl-snapshot-setup` |
| `restore` | Restores the snapshot through the API: workload indices, the cluster state and the Kibana feature state. Refuses while a Kibana resource exists | `make kubectl-restore-snapshot` |
| `verify-restore` | Document counts must equal the snapshot's baseline, index by index | `make kubectl-restore-verify` |
| `start-kibana` | `kubectl apply` of the full stack, which adds Kibana back on the restored saved objects | `make kubectl-stack` |
| `app-start` | Applies the app again with the new cluster's CA and starts it | `make kubectl-app-start` |
| `verify`, `access`, `history` | Checks through ingress, writes the access table again, records the history | `make kubectl-verify`, `make kubectl-creds`, `make kubectl-history` |

It asks you to type `restore` first; `FORCE=1` or `GATED_YES=1` skips the prompt, and
without a terminal it refuses unless one of them is set.

What a restore costs: everything written after the snapshot is lost, the cluster is down
from the delete until the restore is green, and the reinstalled stack has a new HTTP CA
and a new `elastic` password (`make kubectl-creds` prints it). The revision numbers keep
counting; the delete is recorded as a `removed` revision and the healthy marks before it
are dropped, since there is nothing to roll back to across a reinstall. What is restored
and why Kibana is added last is explained in
[docs/helm/README.md](../helm/README.md#make-helm-rollback-restore-reinstall-and-restore).

## Scenarios

Each scenario is one make target that runs start to finish, writes one run with
`kind=scenario` to the flow events, and leaves the cluster healthy.

| Target | What it does | Ends on | Run ends |
| --- | --- | --- | --- |
| `make kubectl-scenario-app-stopped` | Stops the app, snapshots, upgrades, verifies with exact document counts, starts the app | the next version | `ok` |
| `make kubectl-scenario-live-traffic` | Upgrades while the app sends peak traffic; reports the error rate before and during; fails if it is above `APP_MAX_FAIL_PCT` | the next version | `ok` |
| `make kubectl-scenario-bad-tag` | Applies an Elasticsearch image tag that does not exist; shows the image check would have caught it, that the operator stops at the first node and that the cluster still serves on the old version; recovers by applying the previous manifests | the same version | `rolled-back` |
| `make kubectl-scenario-restore-rollback` | A full upgrade is declared broken; shows that applying the previous manifests is refused; recovers with `kubectl-rollback-restore` | the same version | `rolled-back` |
| `make kubectl-scenario-kibana-fail` | Applies a Kibana manifest with a setting Kibana does not know; shows Elasticsearch is untouched and the old Kibana pod keeps serving; recovers by applying the previous manifests | the same version | `rolled-back` |

A step a scenario expects to fail is recorded as `failed` in the flow events and the run
continues; the terminal shows "failed as the scenario intends".

Every scenario starts from whatever version the cluster runs and asks the catalog for
the next step (`TARGET_VERSION` overrides it). `bad-tag` on the last version of the
catalog keeps the version and only breaks the image tag; `kibana-fail` changes no
version and runs anywhere. When the catalog has no newer version, `app-stopped`,
`live-traffic` and `restore-rollback` say so and change nothing;
`make kubectl-teardown FORCE=1 && make kubectl-up` goes back to the baseline in about
four minutes.

`make kubectl-scenario-step STEP=healthy|break-kibana|es-unaffected|serving|declare-broken`
runs one scenario step by hand.

## App control

| Target | What it does |
| --- | --- |
| `make kubectl-app-stop` | `kubectl scale deployment/search-demo --replicas=0` and waits for the pod to go |
| `make kubectl-app-start` | `kubectl apply` of the app with at least one replica. Reads Elasticsearch's CA and the app password again, so it also repairs the app after the stack was reinstalled |
| `make kubectl-traffic-peak`, `-offpeak`, `-pause` | `kubectl apply` of the traffic ConfigMap only, then waits until the app reports the mode |
| `make kubectl-app-report` | Error rate of the app since the upgrade preflight |

## Layout

```
kubectl/
  k3d-cluster.yaml            k3d config for eck-kubectl
  manifests/
    minio/                    namespace, PVC, Deployment, Service, ingresses, bucket Job
    stack/                    namespace, app role, Elasticsearch es01, Kibana kb01, their ingresses
    search-demo/              namespace, config, traffic ConfigMap, Deployment, Service, ingress
scripts/kubectl/
  lib.sh                      names, pins, paths, the revision history and helpers
  render.py                   fills the placeholders of a manifest directory
  up.sh                       runs the stages and emits the flow events
  preflight.sh cluster.sh ingress.sh operator.sh minio.sh stack.sh
  seed.sh app_build.sh app.sh snapshot.sh verify.sh
  status.sh access.sh teardown.sh lint.sh
  upgrade.sh rollback.sh restore.sh scenario.sh upgrade_status.sh prune_images.sh
  plans.sh                    every step once: title, explanation, actor, command
  runner.sh                   runs a plan step by step, with gates and flow events
  roll.sh                     follows the operator pod by pod
mk/kubectl.mk                 the kubectl-* make targets
generated/kubectl/            runtime state, gitignored
  manifests/                  the rendered files that are applied
  applied/<revision>/         a copy of every set of stack manifests that was applied
  applied.tsv  good_revisions.tsv  rollback_point.env
  vendor/                     the pinned upstream manifests, downloaded once
  runtime.env  upgrade.env  restore.env
  runs/<run id>/              files of each upgrade, rollback, restore and scenario run
  snapshots/  certs/  minio-credentials.env  search_demo_es_password
  baseline_snapshot  last_snapshot  access.txt  urls.txt
```

The scripts are a copy of `scripts/helm/` with the Helm calls replaced, not a shared
library: the two paths can be read and changed independently, at the price of the
snapshot, seed, verify and roll-watching logic existing twice.

## Flow events

The path writes to `generated/flow/events.jsonl` with flow name `kubectl`, following
[`docs/flow/CONTRACT.md`](../flow/CONTRACT.md) (see [docs/flow/README.md](../flow/README.md)): the same run kinds and step ids as the Helm path, with
`kubectl-apply`, `kubectl-apply-kibana` and `kubectl-rollback` in place of
`helm-upgrade` and `helm-rollback`, and `kubectl` as the actor of every step that
applies or deletes. The flow bridge reports the applied revisions as the optional
`kubectl` section of the state, and the page shows them under "Applied manifests".
Restart a bridge that was started before this path existed: `make flow-stop && make flow`.

## Differences from the Helm path

- Nothing is a Helm release. The history is the saved revisions described above, and
  `make kubectl-diff` shows a change before it is applied.
- An upgrade applies Elasticsearch and Kibana separately, in that order.
- The rollback check also refuses when a newer Kibana has migrated the saved objects.
- Secrets are created with `kubectl create secret`, outside the manifest files, instead
  of travelling through Helm values.
- ingress-nginx and the operator come from their projects' static manifests, pinned by
  version and downloaded once into `generated/kubectl/vendor/`.
- The SLM policy is named `eck-kubectl-critical`.
- The GitOps `make teardown` removes the whole `generated/` directory, which includes
  `generated/kubectl/`. Run `make kubectl-teardown` first if both have been used.
