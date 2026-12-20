# Helm path

The Helm path builds the same demo stack as the GitOps path, with the Helm CLI as the
only tool that writes to Kubernetes. There is no Argo CD and no Gitea: the desired state
is the values files in `helm/values/` plus two small local charts, and a change reaches
the cluster when someone runs `helm upgrade`.

```bash
cp .env.example .env     # once
make helm-up             # about 4 minutes from no cluster
make helm-status
make helm-teardown
```

`make helm-up` ends with a table of URLs and credentials. Everything it generates lives
under `generated/helm/`.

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
| `master` | `es01-es-master-0..2` | `master` | 1 Gi each |
| `data` | `es01-es-data-0..2` | `data`, `ingest` | 2 Gi each |

The whole stack requests about 11 Gi of memory.

Hostnames follow the GitOps path: `es01`, `kb01`, `minio`, `s3` and `search` under
`<HOST_IP_DASHED>.sslip.io`.

The two paths cannot run at the same time because both clusters publish host ports 80
and 443. `make helm-up` refuses to start while the `eck-gitops` cluster exists.

## Targets

| Target | What it does |
| --- | --- |
| `make helm-up` | Runs every stage below in order and prints the access table |
| `make helm-teardown` | Deletes the `eck-helm` cluster and `generated/helm/`. Asks first; `FORCE=1` skips the prompt |
| `make helm-status` | Releases, Elasticsearch and Kibana health, node versions and roles, snapshots |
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
| `helm-stack-wait-es` | `roll-elasticsearch` | Waits until `es01` is green with six nodes on the desired version |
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
| `HELM` | resolved by `scripts/common.sh` | Helm binary to use when the first `helm` on `PATH` is not Helm |

When `HELM_ES_VERSION` is unset, a new cluster starts at the catalog baseline and a
running cluster keeps the version its `eck-stack` release already has. That is what
makes a second `make helm-up` safe after an upgrade: it never rolls the cluster back to
the baseline.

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
mk/helm.mk                    the helm-* make targets
generated/helm/               runtime state, gitignored
  runtime.env                 host IP and URLs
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
desired version and the operator has observed the latest generation.

**Lost state.** If `generated/helm/` is deleted while the cluster is running, the next
stage run restores the MinIO credentials, the certificates and the app password from the
cluster's secrets instead of generating new ones.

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
`skipped` and the run ends as `failed`. Names follow `docs/flow/CONTRACT.md`.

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
