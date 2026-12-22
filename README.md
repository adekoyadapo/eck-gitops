# Elastic Stack Zero-Downtime Upgrade Demos (ECK & ECE)

This repository demonstrates repeatable, zero-downtime Elasticsearch and Kibana upgrades (`8.19.5 → 8.19.26 → 9.x`) across four operational paths: three on **Elastic Cloud on Kubernetes (ECK)** running in local `k3d` clusters (**GitOps with Argo CD**, **Helm**, and **kubectl**), and one on **Elastic Cloud Enterprise (ECE)** driven through the ECE Deployments REST API. Each path includes preflight checks, continuous client traffic (`search-demo`), verification gates, failure scenarios, and rollback workflows, paired with **Elastic Orchestrator Flow**, a local live and replay visualizer.

---

## Four Upgrade Paths

| Path | What it upgrades | Where it runs | Entry `make` target | Documentation |
|------|------------------|---------------|---------------------|---------------|
| **ECK GitOps** | `es01` (3 mixed nodes) + `kb01`, optional `es02` (2 nodes), ECK 3.5.0 | Local `k3d` cluster (`eck-gitops`) with in-cluster Gitea, Argo CD, and MinIO | `make up` | [GitOps path](#gitops-path-details) |
| **ECK Helm** | `es01` (3 masters + 3 data nodes) + `kb01`, ECK 3.6.0 | Local `k3d` cluster (`eck-helm`) with Helm releases and MinIO | `make helm-up` | [docs/helm/README.md](docs/helm/README.md) |
| **ECK kubectl** | `es01` (3 masters + 3 data nodes) + `kb01`, ECK 3.6.0 | Local `k3d` cluster (`eck-kubectl`) with plain YAML manifests and MinIO | `make kubectl-up` | [docs/kubectl/README.md](docs/kubectl/README.md) |
| **ECE API** | `eck-flow-*` deployment (1–3 zones ES + Kibana) | Existing remote or on-prem Elastic Cloud Enterprise installation | `make ece-up` | [docs/ece/README.md](docs/ece/README.md) |

The three `k3d` paths (`eck-gitops`, `eck-helm`, `eck-kubectl`) bind host ports `80` and `443` for `ingress-nginx` (`*.127-0-0-1.sslip.io` by default), so only one local `k3d` cluster can run at a time. Each `*-up` target checks for the other two clusters before starting, and every `kubectl`/`helm` command passes its explicit kube context (`k3d-eck-gitops`, `k3d-eck-helm`, or `k3d-eck-kubectl`) without switching your active context.

---

## Prerequisites

### Common host tools

- macOS or Linux (`arm64` or `x86_64`)
- `bash`, `python3` (3.10+), `curl`, `jq`, `git`, `openssl`

### Local ECK paths (GitOps, Helm, kubectl)

- **Docker Engine** (Docker Desktop, Colima, or Rancher Desktop): **16 GiB RAM minimum** (~23 GiB recommended; 8–11 vCPUs)
- `k3d` (v5.6+) and `kubectl` (v1.28+)
- `helm` (v3.12+ or v4) — required for the **GitOps** and **Helm** paths (not required for the **kubectl** path)
- Optional for GitOps: `argocd` CLI and `mc` (MinIO client). `make tools-argocd` and `make tools-mc` install them via Homebrew or create container wrappers under `generated/bin/`.

### ECE path

- Network access and API credentials (`ECE_URL`, `ECE_USER`, `ECE_PASSWORD`) for an existing Elastic Cloud Enterprise coordinator (`:12443`) with the target Elastic Stack versions installed in `ECE_REGION`.
- No local Docker or Kubernetes cluster is required.

### Elastic Orchestrator Flow UI

- `make flow` runs the Python 3 standard-library bridge (`tools/flow/bridge.py`) and builds `ui/flow` when `node` (v24+) and `npm` (v11+) are installed.

---

## Quick Start

Copy `.env.example` once before running any path:

```bash
cp .env.example .env
```

Run `make help` at any time to list every available target across `Makefile` and `mk/*.mk`.

### 1. ECK GitOps path

Edit `.env` to replace `MINIO_ACCESS_KEY` and `MINIO_SECRET_KEY` with local values, then run:

```bash
make preflight
make validate
make up                              # bootstrap k3d, ECK, Argo CD, Gitea, MinIO, app, Gate 0
make status                          # cluster health, node versions, Argo CD sync state
make patch                           # 8.19.5 -> 8.19.26 via scratch/<run-id> + Argo CD sync
make upgrade TARGET_VERSION=9.4.10   # major/minor upgrade (validated against config/versions.yaml)
make teardown                        # delete cluster, scratch/* branches, and generated/
```

### 2. ECK Helm path

Generates its own local MinIO and app credentials automatically when `.env` keeps the `replace-with-*` placeholders:

```bash
make helm-up                         # bootstrap eck-helm, charts, data, app, baseline snapshot
make helm-status                     # Helm releases, history, ES/Kibana health, node roles
make helm-patch                      # 8.19.5 -> 8.19.26
make helm-upgrade                    # next allowed version from config/versions.yaml
make helm-scenario-bad-tag           # also: -app-stopped, -live-traffic, -kibana-fail, -restore-rollback
make helm-teardown FORCE=1           # delete eck-helm and generated/helm/
```

Full reference: [docs/helm/README.md](docs/helm/README.md).

### 3. ECK kubectl path

Uses only `kubectl apply` of rendered manifests from `kubectl/manifests/` and records each applied manifest revision under `generated/kubectl/applied/`:

```bash
make kubectl-up                                # bootstrap eck-kubectl, manifests, data, app, snapshot
make kubectl-status                            # workloads, applied revisions, ES/Kibana health
make kubectl-diff KUBECTL_ES_VERSION=8.19.26   # preview manifest diff without changing the cluster
make kubectl-patch                             # 8.19.5 -> 8.19.26 (ES apply -> roll -> Kibana apply)
make kubectl-upgrade                           # next allowed version from config/versions.yaml
make kubectl-history                           # table of saved manifest revisions
make kubectl-teardown FORCE=1                  # delete eck-kubectl and generated/kubectl/
```

Full reference: [docs/kubectl/README.md](docs/kubectl/README.md).

### 4. ECE API path

Set `ECE_URL`, `ECE_USER`, and `ECE_PASSWORD` in `.env`, then run:

```bash
make ece-preflight                             # check ECE API connectivity, versions, and allocators
make ece-up                                    # create eck-flow-demo deployment and start local search-demo app
make ece-status                                # show deployment health, versions, and search-demo status
make ece-upgrade ECE_TARGET_VERSION=8.19.23    # single-hop plan upgrade via PUT /api/v1/deployments/<id>
make ece-chain                                 # multi-hop upgrade across ECE_PATH
make ece-teardown FORCE=1                      # initiate shutdown of eck-flow-demo
make ece-clean                                 # shut down and delete leftover eck-flow-* deployments
```

Full reference: [docs/ece/README.md](docs/ece/README.md).

---

## Elastic Orchestrator Flow (Live & Replay UI)

**Elastic Orchestrator Flow** (`ui/flow` + `tools/flow`) is a local web view that visualizes upgrades step by step across ECK (`gitops`, `helm`, `kubectl`) and `ece`: the active pipeline step, which actor performs it (`engineer`, `helm`, `kubectl`, `argocd`, `eck-operator`, `elasticsearch`, `kibana`), node-by-node rolling restarts, operator predicates, and workload health.

```bash
make flow        # build ui/flow if needed and start the bridge at http://127.0.0.1:8098
make flow-stop   # stop the background flow bridge
make test-flow   # run offline bridge and event instrumentation tests
```

- **Live mode**: When one of the local clusters (`eck-gitops`, `eck-helm`, `eck-kubectl`) or an in-scope ECE deployment (`eck-flow-*`) is reachable, the bridge polls read-only state and streams step events from `generated/flow/events.jsonl` over Server-Sent Events (`/api/flow/stream`).
- **Replay mode**: Only synthetic/illustrative demo replays ship in the repository (`gitops-patch-8.19.5-8.19.26` and `helm-hypothetical-mid-roll-crash` bundled in `ui/flow/src/replays/`, plus `synthetic-ece-3zone-major` and `synthetic-ece-failed-rollback` in `tools/flow/replays/`). Pre-recorded real runs do not ship in the repo; fresh recordings you capture locally into `tools/flow/replays/` appear first in the picker and are badged **Recorded run**.
- **Recording fresh runs locally**: Start the bridge (`make flow`), arm recording before running any scenario, and optionally publish redacted evidence bundles into `docs/samples/<run-id>/`:

```bash
# 1. GitOps path (cluster eck-gitops)
make flow
make flow-record ID=gitops-patch TITLE="GitOps patch es01" && make patch
make flow-record ID=gitops-upgrade TITLE="GitOps major upgrade" && make upgrade TARGET_VERSION=9.4.10
make flow-record ID=gitops-bad-tag TITLE="GitOps bad-tag scenario" && make scenario-bad-tag
# (also: make scenario-happy, make scenario-mid-upgrade-fail, make scenario-restore-rollback, make scenario-kibana-fail)
make evidence RUN_ID=<run-id> && bash scripts/publish_sample.sh <run-id>

# 2. Helm path (cluster eck-helm)
make flow
make flow-record ID=helm-patch TITLE="Helm patch" && make helm-patch
make flow-record ID=helm-upgrade TITLE="Helm upgrade" && make helm-upgrade
make flow-record ID=helm-bad-tag TITLE="Helm bad-tag scenario" && make helm-scenario-bad-tag
# (also: make helm-scenario-app-stopped, make helm-scenario-live-traffic, make helm-scenario-kibana-fail, make helm-scenario-restore-rollback)

# 3. kubectl path (cluster eck-kubectl)
make flow
make flow-record ID=kubectl-patch TITLE="kubectl patch" && make kubectl-patch
make flow-record ID=kubectl-upgrade TITLE="kubectl upgrade" && make kubectl-upgrade
make flow-record ID=kubectl-bad-tag TITLE="kubectl bad-tag scenario" && make kubectl-scenario-bad-tag
# (also: make kubectl-scenario-app-stopped, make kubectl-scenario-live-traffic, make kubectl-scenario-kibana-fail, make kubectl-scenario-restore-rollback)

# 4. ECE API path (deployment eck-flow-*)
FLOW_PATH=ece make flow-record-ece ID=ece-upgrade TITLE="ECE upgrade" CMD="make ece-upgrade ECE_TARGET_VERSION=8.19.23"
FLOW_PATH=ece make flow-record-ece ID=ece-chain TITLE="ECE upgrade chain" CMD="make ece-chain"
FLOW_PATH=ece make flow-record-ece ID=ece-failed-plan TITLE="ECE failed plan and rollback" CMD="make ece-scenario-fail && make ece-rollback"
```

Documentation:
- [docs/flow/README.md](docs/flow/README.md) — flow bridge architecture, endpoints, and replay recording
- [ui/flow/README.md](ui/flow/README.md) and [ui/flow/SOURCES.md](ui/flow/SOURCES.md) — UI development, mock-live server, and ECK/ECE behavior sources
- [docs/flow/CONTRACT.md](docs/flow/CONTRACT.md) — JSON event and state contract between scripts, bridge, and UI

A separate stdlib operator console for triggering allowlisted GitOps `make` targets in a browser is available via `make ui` / `make ui-stop` on `http://127.0.0.1:8099` (see [tools/console/README.md](tools/console/README.md)).

---

## ECE Path Details

The ECE path (`scripts/ece/`, `mk/ece.mk`, [docs/ece/README.md](docs/ece/README.md)) upgrades a live deployment through the Elastic Cloud Enterprise REST API (`/api/v1/deployments`).

- **Required `.env` credentials**: `ECE_URL` (for example `https://ece-coordinator.example:12443`), `ECE_USER`, and `ECE_PASSWORD`.
- **TLS handling**: Requests to ECE use `curl -k` because ECE coordinator and deployment endpoints typically use self-signed or private-CA certificates in lab and internal environments.
- **Deployment isolation**: Scripts operate strictly on deployments named `eck-flow-*` (`eck-flow-${ECE_DEPLOYMENT_SUFFIX}`, default `eck-flow-demo`). `make ece-teardown` refuses names outside `eck-flow-*` and requires `FORCE=1`.
- **Key variables**:
  - `ECE_START_VERSION` (default `8.19.5`): initial Elasticsearch and Kibana version for `make ece-up`.
  - `ECE_TARGET_VERSION` (for example `8.19.23`): target version for `make ece-upgrade` and `make ece-preflight`.
  - `ECE_PATH` (default `"8.19.23 9.4.9"`): space-separated upgrade hops executed sequentially by `make ece-chain`.
  - `ECE_ZONE_COUNT` (optional): overrides automatic allocator zone-count detection (`1`–`3` zones).
  - `ECE_REGION` (default `ece-region`), `ECE_DEPLOYMENT_SUFFIX` (default `demo`), `ECE_TEMPLATE_ID` (default `default`).
  - `ECE_DEPLOY_APP` (default `1`), `ECE_APP_PORT` (default `8097`), `ECE_TRAFFIC_MODE` (default `offpeak`), `ECE_APP_REQUIRED` (default `0`): control the local `app/search_demo` process started by `make ece-up` at `http://127.0.0.1:8097` (stopped by `make ece-app-stop`, `make ece-teardown`, or `make ece-clean`).
- **Chained upgrade and failure/traffic targets**:
  ```bash
  make ece-up ECE_START_VERSION=8.19.5 ECE_ZONE_COUNT=1
  make ece-app-mode MODE=peak
  make ece-chain ECE_PATH="8.19.23 9.4.9"
  make ece-app-report
  make ece-app-stop
  make ece-scenario-fail     # submit an invalid plan setting and observe plan failure
  make ece-rollback          # cancel a pending failed plan
  ```

---

## GitOps Path Details

Unlike the Helm, kubectl, and ECE paths (documented under `docs/<path>/README.md`), the GitOps path lives at the root `Makefile`, `charts/eck-stack/`, `argocd/`, and `scripts/*.sh`:

- **Version catalog**: `config/versions.yaml` defines the baseline (`8.19.5`), latest `8.19` stepping-stone patch (`8.19.26`), valid `9.x` major targets from `8.19.26` (`9.4.10`, `9.5.8`, `9.6.0`), and sequential `9.x` hops. `scripts/version_catalog.py` enforces valid transitions across GitOps, Helm, and kubectl.
- **Branching and manual sync**: `main` holds the baseline configuration in in-cluster Gitea. Each upgrade creates an ephemeral `scratch/<run-id>` branch, bumps `charts/eck-stack/values.yaml` (`CLUSTER=es01` or `CLUSTER=es02`), pushes to Gitea, and triggers an explicit manual Argo CD sync:
  - **Wave 0 (`PreSync`)**: image existence, health, and fresh snapshot check
  - **Wave 10 / 15**: `es01` (wave 10) or `es02` (wave 15) `Elasticsearch` CR rolling restart
  - **Wave 20**: `kb01` `Kibana` CR upgrade
  - **Wave 30 (`PostSync`)**: node version parity, green health, document counts, and smoke queries
- **Gated and step-by-step upgrades**: Use `make patch-gated` or `make upgrade-gated` for interactive prompts before each step, or run `make scratch-branch`, `make upgrade-preflight`, `make upgrade-prepare`, `make upgrade-push`, `make upgrade-sync`, and `make verify-gates` individually.
- **Rollback vs. restore**: Elasticsearch does not support in-place version downgrades once a node has started on a newer version.
  - `make rollback-config`: reverts a failed configuration or bad image tag on `scratch/<run-id>` before nodes upgrade (`make scenario-bad-tag`).
  - `make rollback-restore`: deletes the upgraded cluster, deploys a fresh cluster at the pre-upgrade version, and restores the Gate 0 snapshot from the retained MinIO PVC (`make scenario-restore-rollback`).
- **Failure drills**: `make scenario-happy`, `make scenario-bad-tag`, `make scenario-mid-upgrade-fail`, `make scenario-restore-rollback`, and `make scenario-kibana-fail`.
  - `make scenario-mid-upgrade-fail` injects a CPU-throttled (`10m`) rolling upgrade on `es01`, observes the mid-roll stall for `SCENARIO3_STALL_TIMEOUT` (default `180s`, logging progress every `SCENARIO3_PROGRESS_INTERVAL=30s`), terminates the stuck Argo CD sync, pushes unthrottled recovery values (`SCENARIO3_RECOVER_TIMEOUT=600s`), and falls back to snapshot restore (`SCENARIO3_FALLBACK_RESTORE=1`, `SCENARIO3_RESTORE_TIMEOUT=600s`) if needed. Expected duration is ~9–11 minutes under a hard overall deadline of `SCENARIO3_TIMEOUT=1200` (20 minutes), with an `EXIT` trap that cleans up stuck syncs and CPU throttling on timeout or interruption.
- **Workload traffic (`search-demo`)**: Toggle load with `make traffic-peak`, `make traffic-offpeak`, and `make traffic-pause` (see [docs/APP_STRATEGY.md](docs/APP_STRATEGY.md)).

---

## Safety Notes

- **Secrets stay out of Git**: `.env`, `*.env` (except `.env.example`), `*.pem`, `*.key`, `*.crt`, `kubeconfig*`, `generated/`, and `docs/runs/` are gitignored.
- **Credential handling**:
  - `ECE_URL`, `ECE_USER`, and `ECE_PASSWORD` in `.env` are never printed by ECE targets; `make ece-creds` writes endpoint metadata to `generated/ece/access.txt` and stores the deployment password in `generated/ece/elastic_password` (`chmod 600`).
  - On the `k3d` paths, `make urls`, `make helm-urls`, and `make kubectl-urls` print ingress URLs without passwords. `make creds`, `make helm-creds`, and `make kubectl-creds` inspect local `k3d` cluster secrets and write `0600` `access.txt` files under `generated/`.
  - Both the Flow bridge (`tools/flow`) and local console (`tools/console`) bind to `127.0.0.1`, reject non-local `Host`/`Origin` headers, and strip passwords and tokens from streamed payloads.
- **Scoped teardowns**: `make teardown`, `make helm-teardown`, and `make kubectl-teardown` delete only their respective `k3d` cluster (`eck-gitops`, `eck-helm`, `eck-kubectl`) and local `generated/` state. `make ece-teardown` and `make ece-clean` act only on deployments prefixed with `eck-flow-`.

---

## Repository Layout

```text
.
├── Makefile                    # Root targets (GitOps path, console UI, includes mk/*.mk)
├── .env.example                # Tracked environment template with safe placeholders
├── config/
│   └── versions.yaml           # Shared Elastic Stack version catalog and upgrade rules
├── mk/
│   ├── helm.mk                 # make helm-* targets
│   ├── kubectl.mk              # make kubectl-* targets
│   ├── ece.mk                  # make ece-* targets
│   └── flow.mk                 # make flow* and test-flow targets
├── argocd/                     # Argo CD AppProject and Application templates (GitOps path)
├── charts/eck-stack/           # Helm chart for GitOps path (sync waves + PreSync/PostSync hooks)
├── manifests/                  # k3d cluster template and supporting manifests (GitOps path)
├── helm/                       # k3d config, chart values, and local charts (Helm path)
├── kubectl/                    # k3d config and parameterized YAML manifests (kubectl path)
├── app/                        # Continuous Python search-demo workload and unit tests
├── scripts/
│   ├── *.sh, version_catalog.py # GitOps lifecycle, gates, scenarios, sample redaction
│   ├── lib/flow_events.sh      # Step-event emitter for Elastic Orchestrator Flow
│   ├── helm/                   # Helm path scripts
│   ├── kubectl/                # kubectl path scripts and manifest renderer
│   └── ece/                    # ECE REST API scripts and traffic generator
├── tools/
│   ├── flow/                   # Read-only Flow HTTP/SSE bridge, validator, synthetic & local replays
│   └── console/                # Local operator web console (127.0.0.1:8099)
├── ui/flow/                    # Elastic Orchestrator Flow React + TypeScript frontend
├── docs/
│   ├── helm/                   # Helm path guide
│   ├── kubectl/                # kubectl path guide
│   ├── ece/                    # ECE path guide, upgrade flow, and scrubbed API payloads
│   ├── flow/                   # Flow bridge guide and CONTRACT.md
│   ├── samples/                # Locally published redacted GitOps samples (scripts/publish_sample.sh)
│   └── runs/                   # Raw per-run logs and reports (gitignored)
└── generated/                  # Runtime credentials, certs, rendered manifests (gitignored)
```

---

## Status and Validation

Validated end to end (pre-recorded real runs are not shipped in git; record fresh validations locally with `make flow-record`, `make flow-record-ece`, and `scripts/publish_sample.sh`):
- **ECK GitOps (`make up`, `make patch`, `make upgrade`, `make scenario-*`)**: Validated on local `k3d` (`eck-gitops`, ECK 3.5.0) across bootstrap, Gate 0 SLM snapshot and restore drill, `8.19.5 → 8.19.26 → 9.x` upgrades, and failure/rollback scenarios (synthetic demo in `ui/flow/src/replays/gitops-patch-8.19.5-8.19.26.json`).
- **ECK Helm (`make helm-up`, `make helm-patch`, `make helm-upgrade`, `make helm-scenario-*`)**: Validated on local `k3d` (`eck-helm`, ECK 3.6.0, 3 masters + 3 data nodes) across `8.19.5 → 8.19.26 → 9.4.10 → 9.5.8` and all five scenarios (`app-stopped`, `live-traffic`, `bad-tag`, `kibana-fail`, `restore-rollback`); see [docs/helm/README.md](docs/helm/README.md).
- **ECK kubectl (`make kubectl-up`, `make kubectl-patch`, `make kubectl-upgrade`, `make kubectl-scenario-*`)**: Validated on local `k3d` (`eck-kubectl`, ECK 3.6.0, 3 masters + 3 data nodes) across `8.19.5 → 8.19.26 → 9.4.10 → 9.5.8`, saved manifest revisions, and rollback/restore scenarios (see [docs/kubectl/README.md](docs/kubectl/README.md)).
- **Elastic Orchestrator Flow (`make flow`, `make test-flow`, `ui/flow`)**: Validated via offline unit/contract tests (`make test-flow`, `npm run check`), headless Playwright checks, live cluster polling, and synthetic/recorded replay validation.

- **ECE (`make ece-*`)**: Validated on an existing ECE 4.2.2 install (region `ece-region`) with a 3-zone `eck-flow-demo` deployment (1 GB per node, insecure TLS).
  - Upgrade hops: `8.19.5 → 8.19.23 → 9.4.9 → 9.5.8`, healthy after each hop. ECE refused `8.19.23 → 9.2.8` (`upgrade_path_not_allowed`); `make ece-preflight` reads the allowed targets from ECE and refuses a disallowed hop before submitting.
  - Traffic: the sample app was calibrated at about 2 writes/s and 1 read/s (offpeak) and 40 writes/s and 10 reads/s (peak). During the recorded `9.4.9 → 9.5.8` hop at peak (about 7 minutes, rolling zone by zone) it made 4,130 reads with 0 failures and 16,520 writes with 16 failures, all in one second during the zone-1 rotation.
  - Failure: a plan with an invalid Elasticsearch setting was accepted by the API and failed in `rolling-upgrade` after 4 start attempts (about 213 s). ECE reverted the changed instance but left the deployment unhealthy until `make ece-rollback` re-applied a clean plan; ECE did not roll back the deployment by itself within the 600 s observation window.
  - Not validated: peak traffic during the `8.19.5 → 8.19.23` and `8.19.23 → 9.4.9` hops, behaviour beyond 600 s of a failed plan, a fresh `make ece-up` in the final run, and `9.4.9` or `9.2.8` as a direct hop from `8.19.5`. Details and logs: [docs/ece/README.md](docs/ece/README.md).

---

## License

Licensed under the [Apache License 2.0](LICENSE).
