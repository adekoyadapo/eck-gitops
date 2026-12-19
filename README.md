# ECK GitOps Upgrade Demo

[![ECK](https://img.shields.io/badge/ECK-3.5.0-blue.svg)](https://www.elastic.co/guide/en/cloud-on-k8s/current/index.html)
[![Elasticsearch](https://img.shields.io/badge/Elasticsearch-9.5.3%20%E2%86%92%209.6.0-green.svg)](https://www.elastic.co/guide/en/elasticsearch/reference/current/index.html)
[![Argo CD](https://img.shields.io/badge/Argo%20CD-v2.14.2-orange.svg)](https://argo-cd.readthedocs.io/)
[![k3d](https://img.shields.io/badge/k3d-Kubernetes-blueviolet.svg)](https://k3d.io/)

A locally runnable, production-grade GitOps workflow for upgrading Elasticsearch and Kibana on **Elastic Cloud on Kubernetes (ECK)**: **Git (Gitea) → Helm values → Argo CD → ECK Custom Resources**, featuring automated preflight/postflight gates, continuous simulated application traffic, failure drills, and snapshot-based disaster recovery.

---

## Table of contents

- [What & Why](#what--why)
  - [The Upgrade Story: 9.5.3 → 9.6.0](#the-upgrade-story-953--960)
  - [Core Principles](#core-principles)
- [Architecture](#architecture)
- [Prerequisites & Sizing](#prerequisites--sizing)
- [Quickstart](#quickstart)
  - [1. Configure Environment](#1-configure-environment)
  - [2. Preflight Verification](#2-preflight-verification)
  - [3. Full Cluster Bootstrap](#3-full-cluster-bootstrap)
  - [4. Live Monitoring & Endpoints](#4-live-monitoring--endpoints)
- [Upgrade Workflows](#upgrade-workflows)
  - [Branching Model](#branching-model)
  - [Automated Minor Upgrade](#automated-minor-upgrade)
  - [Interactive Gated Upgrade](#interactive-gated-upgrade)
  - [Patch Upgrade](#patch-upgrade)
  - [Step-by-Step Manual Upgrade](#step-by-step-manual-upgrade)
- [Search Application & Traffic Profiles](#search-application--traffic-profiles)
- [Failure & Rollback Scenarios](#failure--rollback-scenarios)
  - [Rollback Mechanics: Config vs. Version/Data](#rollback-mechanics-config-vs-versiondata)
- [Evidence Collection & Sample Publishing](#evidence-collection--sample-publishing)
- [Teardown & Cleanup](#teardown--cleanup)
- [In-Cluster Gitea vs. Optional Push-GitHub](#in-cluster-gitea-vs-optional-push-github)
- [Go-Public Checklist](#go-public-checklist)
- [Makefile Target Reference](#makefile-target-reference)

---

## What & Why

Upgrading stateful, distributed database clusters in Kubernetes is often treated as a nerve-wracking, manual operation. While stateless applications roll forward seamlessly, upgrading data-tier components like Elasticsearch requires strict validation, deprecation reviews, sequential node restarts, and an ironclad rollback plan.

This project demonstrates how combining **ECK (Elastic Cloud on Kubernetes)** and **Argo CD GitOps** turns stateful upgrades into a declarative, auditable, and repeatable process.

### The Upgrade Story: 9.5.3 → 9.6.0

Rather than showcasing a trivial patch bump (e.g., `9.5.3` → `9.5.4`), this demo executes a **minor version boundary upgrade (9.5.3 → 9.6.0)** within the major **9.x** line:
- **Minor vs. Patch**: Crossing minor boundaries exercises deprecation checks, Lucene index format updates, feature flags, and rolling cluster coordination.
- **ECK Compatibility**: ECK **3.5.0** natively supports both Elasticsearch and Kibana across 8.x and 9.x releases ([ECK Stack Compatibility](https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s#stack-compatibility)).
- **Sequential ECK Orchestration**: ECK guarantees safe rolling restarts—upgrading master-eligible nodes, data nodes, and Kibana in the required sequence while maintaining quorum and shard availability.

### Core Principles

1. **Declarative GitOps**: Desired state lives in `charts/eck-stack/values.yaml`. An upgrade is a single-line version bump committed to a branch.
2. **Gate 0 Safety Net**: No upgrade proceeds without an immediate, verified snapshot and restore drill. If Gate 0 fails, the upgrade never begins.
3. **Manual Sync Policy**: Upgrades use manual Argo CD sync (`syncPolicy` without automation). The operator explicitly triggers sync waves, preventing accidental production rollouts.
4. **PreSync & PostSync Verification**: Argo CD hooks execute automated preflight checks (image existence, ECK compatibility, cluster green health, fresh snapshot) and postflight checks (node versions, shard health, document count parity, query smoke tests).
5. **Continuous Resilience**: An in-cluster Python search app (`search-demo`) writes and queries Elasticsearch throughout the upgrade, verifying zero data loss under rolling node restarts.
6. **No In-Place Downgrades**: Elasticsearch indices are forward-compatible only. When an upgrade goes catastrophic, rollback requires deploying a fresh cluster at the previous version and restoring from the durable Gate 0 snapshot on retained storage.

---

## Architecture

```text
                                 ┌────────────────────────────────────────────────────────┐
                                 │                   Operator / Workstation               │
                                 │  make up | make watch | make upgrade | make creds      │
                                 └───────────┬────────────────────────────┬───────────────┘
                                             │ git push                   │ kubectl / helm / curl
                                             ▼                            ▼
┌────────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│ k3d Cluster (eck-gitops)                                                                                       │
│                                                                                                                │
│  ┌───────────────────────┐                      ┌───────────────────────────────────────────────────────────┐  │
│  │ In-Cluster Gitea      │                      │ Argo CD (Namespace: argocd)                               │  │
│  │  main: bootstrap      │◄─────────────────────┤  Application: eck-stack (Manual Sync Policy)              │  │
│  │  scratch/<run-id>     │   Git Polling / Webhook  │  PreSync Hook (Wave 0): preflight + snapshot check         │  │
│  └───────────────────────┘                      │  Sync Wave 10: Elasticsearch CR                           │  │
│                                                 │  Sync Wave 20: Kibana CR                                  │  │
│                                                 │  PostSync Hook (Wave 30): version, health, doc counts     │  │
│                                                 └─────────────┬─────────────────────────────┬───────────────┘  │
│                                                               │ Helm Render                 │ Helm Render      │
│                                                               ▼                             ▼                  │
│                                                 ┌───────────────────────────┐ ┌─────────────────────────────┐  │
│                                                 │ Elasticsearch CR (Wave 10)│ │ Kibana CR (Wave 20)         │  │
│                                                 └─────────────┬─────────────┘ └─────────────┬───────────────┘  │
│                                                               │ Reconcile                   │ Reconcile        │
│                                                               ▼                             ▼                  │
│  ┌──────────────────────────────────────────────────────────────────────────────────────────────────────────┐  │
│  │ ECK Operator 3.5.0 (Namespace: elastic-system)                                                           │  │
│  │  - Sequential Rolling Restart (es01-es-default-0 -> 1 -> 2)                                              │  │
│  │  - Automated TLS, Service discovery, Keystore management, License management                             │  │
│  └────────────────────────────────────────────┬─────────────────────────────────────────────┬───────────────┘  │
│                                               │ Manages Pods                                │ Manages Pods     │
│                                               ▼                                             ▼                  │
│  ┌────────────────────────────────────────────────────────────────────────┐ ┌───────────────────────────────┐  │
│  │ Elasticsearch Cluster (3 Nodes)                                        │ │ Kibana (1 Node)               │  │
│  │  - es01-es-default-0, 1, 2 (master, data, ingest)                       │ │  - kb01-kibana                │  │
│  │  - 2 GiB JVM heap / 4 GiB PVC per node                                 │ │  - Connects to es01-es-http   │  │
│  │  - Replicated data streams: orders-* & logs-search-demo                │ │  - Status: /api/status        │  │
│  └──────────────────────────────┬─────────────────────────────────────────┘ └───────────────┬───────────────┘  │
│                                 │ SLM Snapshots (S3 API)                                    │                  │
│                                 ▼                                                           │                  │
│  ┌────────────────────────────────────────────────────────────────────────┐                 │                  │
│  │ MinIO Object Store (Namespace: minio)                                  │                 │                  │
│  │  - Endpoint: https://minio.minio.svc:9000 (repository-s3)               │                 │                  │
│  │  - Retained PVC (survives ES CR / namespace recreation)                │                 │                  │
│  └────────────────────────────────────────────────────────────────────────┘                 │                  │
│                                 ▲                                                           │                  │
│                                 │ Query / Write                                             │                  │
│  ┌──────────────────────────────┴─────────────────────────────────────────┐                 │                  │
│  │ Continuous Search App (search-demo)                                    │                 │                  │
│  │  - ConfigMap: search-app-traffic (peak, offpeak, pause)                │                 │                  │
│  │  - Writes to orders alias, indexes into logs-search-demo               │                 │                  │
│  └────────────────────────────────────────────────────────────────────────┘                 │                  │
│                                 ▲                                                           │                  │
│                                 │ Ingress Routing                                           │                  │
│  ┌──────────────────────────────┴───────────────────────────────────────────────────────────┴────────────────┐  │
│  │ Ingress Controller (ingress-nginx + sslip.io)                                                            │  │
│  │  - https://es01.<ip>.sslip.io (Elasticsearch)                                                            │  │
│  │  - https://kb01.<ip>.sslip.io (Kibana)                                                                   │  │
│  │  - https://argocd.<ip>.sslip.io (Argo CD)                                                                │  │
│  │  - http://gitea.<ip>.sslip.io (Gitea)                                                                    │  │
│  │  - https://minio.<ip>.sslip.io / https://s3.<ip>.sslip.io (MinIO console / S3)                          │  │
│  │  - http://search.<ip>.sslip.io (search app /stats and /healthz)                                          │  │
│  │  - Port-Forward Fallback: make port-forward (localhost:9200, 5601, 8080)                                │  │
│  └──────────────────────────────────────────────────────────────────────────────────────────────────────────┘  │
└────────────────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

---

## Prerequisites & Sizing

### Host Requirements

- **Operating System**: macOS (Apple Silicon / Intel) or Linux (x86_64 / arm64).
- **Docker Engine**: Docker Desktop, Colima, or Rancher Desktop.
- **Resource Sizing**:
  - **Docker RAM**: **~23 GiB** recommended (minimum **16 GiB**).
  - **CPUs**: **8–11** vCPUs allocated to Docker.
  - **Primary Stack Budget**: **~12 GiB** RAM (3 ES nodes @ 2 GiB heap = 6 GiB + overhead + Kibana + MinIO + Argo CD + Gitea + Ingress + ECK).
  - **Disaster Recovery Headroom**: **+4–6 GiB** RAM temporarily during Scenario 4 rollback drill.

### Required Host Tools

Install the following standard command-line tools:
- `docker` (v24+)
- `k3d` (v5.6+)
- `kubectl` (v1.28+)
- `helm` (v3.12+)
- `curl`, `jq`, `git`

### Optional / Helper Tools

You do **not** need `argocd` CLI or MinIO client (`mc`) installed on your workstation beforehand. The Makefile provides automated installers or container wrappers:
- `make tools-argocd`: Installs `argocd` via Homebrew if present, or sets up a containerized alias.
- `make tools-mc`: Installs MinIO Client (`mc`) via Homebrew or sets up a containerized alias.

---

## Quickstart

### 1. Configure Environment

Copy `.env.example` to `.env` to configure versions, resource limits, and cluster names:

```bash
cp .env.example .env
```

Key environment defaults:
- `ES_VERSION_FROM=9.5.3`
- `ES_VERSION_TO=9.6.0`
- `ECK_VERSION=3.5.0`
- `CLUSTER_NAME=eck-gitops`

### 2. Preflight Verification

Run preflight to verify host RAM, CPUs, tools, and Docker registry image tags:

```bash
make preflight
make validate
```

### 3. Full Cluster Bootstrap

Bootstrap the entire stack from zero to Gate 0 with a single command:

```bash
make up
```

`make up` runs the following automated sequence:
1. `make cluster`: Creates the k3d cluster with local-path storage and port mappings.
2. `make ingress`: Deploys `ingress-nginx` controller.
3. `make eck`: Deploys ECK Operator 3.5.0 and enables the Elastic trial license.
4. `make argocd tools-argocd`: Installs Argo CD in namespace `argocd` and ensures the CLI is available for the initial manual sync.
5. `make gitea`: Deploys in-cluster Gitea instance.
6. `make gitea-repo`: Seeds repository `eck-gitops`, creates Argo repo secret, and pushes `main`.
7. `make minio`: Deploys MinIO with a **retained PVC** (`helm.sh/resource-policy: keep`) and configures HTTPS S3 certificates and keystore secrets.
8. `make bootstrap-argocd`: Applies Argo CD `AppProject` and renders root `Application`.
9. `make bootstrap-data`: Ingests initial sample datasets (`orders-*`, `logs-*`).
10. `make app-deploy`: Builds and starts the `search-demo` continuous workload.
11. `make traffic-pause`: Quiesces write traffic for exact doc-count baselining.
12. `make gate0`: Registers `minio-s3` repository, enables SLM policy `eck-gitops-critical`, takes the baseline snapshot, runs a restore drill verifying $\pm 0$ doc delta, and cleans up restore artifacts.
13. Prints the complete ingress URL and credential table and saves it to the gitignored `generated/access.txt` with mode `600`.

### 4. Live Monitoring & Endpoints

Print credentials and access URLs:

```bash
make creds
```

`make creds` reads the live Kubernetes Secrets (with generated-file fallbacks), prints every
service URL, username, and password, and refreshes `generated/access.txt`. To list endpoints
without displaying passwords, run:

```bash
make urls
```

Check cluster health and sync status:

```bash
make status
```

Start the live terminal dashboard:

```bash
make watch
```

Or launch the zero-dependency local web console (runs on the host at `http://localhost:8099`; see [tools/console/README.md](tools/console/README.md)):

```bash
make ui       # start in background (or UI_FOREGROUND=1 make ui)
make ui-stop  # stop background console server
```

The console provides allowlisted `make` action buttons, live SSE ANSI log streaming with history under `generated/console/`, status polling (ES/Kibana/Argo/app `/stats`), and a masked Access panel.

#### Access Endpoints

| Service | Ingress URL (Default) | Port-Forward Fallback (`make port-forward`) | Default Credentials |
|---------|-----------------------|---------------------------------------------|---------------------|
| **Elasticsearch** | `https://es01.<HOST_IP_DASHED>.sslip.io` | `https://localhost:9200` | `elastic` / (from `make creds`) |
| **Kibana** | `https://kb01.<HOST_IP_DASHED>.sslip.io` | `https://localhost:5601` | `elastic` / (from `make creds`) |
| **Argo CD UI** | `https://argocd.<HOST_IP_DASHED>.sslip.io` | `https://localhost:8080` (`make argocd-login`) | `admin` / (from `make creds`) |
| **Gitea UI** | `http://gitea.<HOST_IP_DASHED>.sslip.io` | `http://localhost:3000` | `gitea_admin` / (from `make creds`) |
| **MinIO Console** | `https://minio.<HOST_IP_DASHED>.sslip.io` | — | root user / (from `make creds`) |
| **MinIO S3 API** | `https://s3.<HOST_IP_DASHED>.sslip.io` | — | root user / (from `make creds`) |
| **Search app stats** | `http://search.<HOST_IP_DASHED>.sslip.io/stats` | — | No authentication |
| **Search app health** | `http://search.<HOST_IP_DASHED>.sslip.io/healthz` | — | No authentication |

The locally generated ingress certificate is not publicly trusted. Browsers may require a
one-time certificate exception for HTTPS endpoints; command-line smoke checks can use `curl -k`.
The in-cluster Elasticsearch-to-MinIO path remains HTTPS at
`https://minio.minio.svc.cluster.local:9000` and continues to use the generated demo CA.

---

## Upgrade Workflows

### Branching Model

- **`main`**: Long-lived baseline branch containing the initial `9.5.3` configuration, Helm templates, Argo CD declarations, and documentation.
- **`scratch/<run-id>`**: Disposable ephemeral branch created per upgrade run (`make scratch-branch`). The version bump is committed here and pointed to by Argo CD. After verification, clean it up with `make clean-scratch`.

### Automated Minor Upgrade

To execute the complete minor upgrade from `9.5.3` to `9.6.0`:

```bash
make upgrade
```

What `make upgrade` executes:
1. Runs local preflight validation (`scripts/upgrade_preflight.sh`).
2. Prepares Elasticsearch shard routing and allocation (`scripts/upgrade_prepare.sh`).
3. Switches `search-demo` application traffic to `offpeak` to prevent node overload.
4. Generates a timestamped `RUN_ID`, creates branch `scratch/<RUN_ID>`, bumps `version: "9.6.0"` in `charts/eck-stack/values.yaml`, and pushes to Gitea (`scripts/upgrade_push.sh`).
5. Triggers Argo CD manual sync:
   - **Wave 0 (PreSync)**: Preflight check Job verifies image tags and fresh snapshot status.
   - **Wave 10**: Applies Elasticsearch CR bump; ECK executes sequential rolling node upgrades.
   - **Wave 20**: Applies Kibana CR bump; ECK updates Kibana.
   - **Wave 30 (PostSync)**: Post-upgrade Job verifies version parity (all nodes at 9.6.0), green health, and document counts.
6. Runs local post-upgrade verification gates (`make verify-gates`).
7. Restores application traffic to `peak`.

Check progress anytime with:

```bash
make upgrade-status
```

### Interactive Gated Upgrade

For workshops or controlled operational reviews, run:

```bash
make upgrade-gated
```

This pauses with detailed explanations before every critical step:
- Pre-upgrade snapshot verification.
- Traffic switch from `peak` to `offpeak`.
- Scratch branch push.
- Argo CD sync trigger.
- Verification gates and traffic restoration.

### Patch Upgrade

To bump within the patch line (e.g. `9.5.3` → `9.5.4`):

```bash
make patch PATCH_VERSION=9.5.4
# or interactive:
make patch-gated PATCH_VERSION=9.5.4
```

### Step-by-Step Manual Upgrade

For granular inspection, run each phase individually:

```bash
# 1. Create run ID and scratch branch
export RUN_ID=$(date +%Y%m%d-%H%M%S)
make scratch-branch RUN_ID="$RUN_ID"

# 2. Bump charts/eck-stack/values.yaml to 9.6.0
sed -i '' 's/version: "9.5.3"/version: "9.6.0"/g' charts/eck-stack/values.yaml

# 3. Run pre-upgrade checks and snapshot
make upgrade-preflight
make upgrade-prepare
make traffic-offpeak

# 4. Commit and push scratch branch to Gitea
make upgrade-push RUN_ID="$RUN_ID"

# 5. Trigger Argo CD manual sync
make upgrade-sync RUN_ID="$RUN_ID"

# 6. Verify cluster health, versions, and doc counts
make verify-gates
make traffic-peak
```

---

## Search Application & Traffic Profiles

An in-cluster Python application (`app/search_demo.py`) simulates continuous customer traffic against Elasticsearch during the upgrade.

### Index, Alias, and ILM Strategy

- **Orders (`orders` write alias → `orders-000001`, …)**:
  - 3 primary shards (one per node), 1 replica shard.
  - Strict dynamic mapping; managed by ILM policy `orders-policy`.
- **Logs (`logs-search-demo` data stream)**:
  - 1 primary shard, 1 replica shard; managed by ILM policy `logs-search-policy`.
- **Resilience**: The client connects via in-cluster Service DNS (`es01-es-http`), validates CA certs, and retries on HTTP `429`, `502`, `503`, and `504` status codes. Upgrades succeed if error rates remain below `APP_MAX_FAIL_PCT` (default: 1%).

### Traffic Profiles

Traffic modes are toggled via the `search-app-traffic` ConfigMap:

| Mode | Writes / sec | Searches / sec | Purpose | Make Target |
|------|-------------:|---------------:|---------|-------------|
| **`peak`** | ~30 | ~60 | Simulates active business hours | `make traffic-peak` |
| **`offpeak`** | ~3 | ~6 | Safe background load during node rollouts | `make traffic-offpeak` |
| **`pause`** | 0 | 0 | Quiesced state for Gate 0 snapshots & doc parity checks | `make traffic-pause` |

Inspect application metrics:

```bash
make app-status    # Deployment status and current traffic profile
make app-stats     # Real-time /stats JSON (total ops, failures, latency)
make app-logs      # Stream application container logs
```

---

## Failure & Rollback Scenarios

The test suite includes five failure drills covering the full spectrum of GitOps failure modes:

| ID | Scenario | Trigger | Detection | Rollback Strategy | Validation | Traffic | Make Target |
|:--:|----------|---------|-----------|-------------------|------------|:-------:|-------------|
| **1** | **Happy-Path Minor Upgrade** | Bump 9.5.3 → 9.6.0 via scratch branch | PreSync & PostSync Jobs pass; Argo Healthy | N/A | Node versions uniform at 9.6.0; doc counts match | `offpeak` | `make scenario-happy` |
| **2** | **Bad Image Tag** | Set image tag to non-existent `9.6.99-nonexistent` | Pods in `ImagePullBackOff`; Argo sync Degraded | **Config Rollback (`git revert`)**: Old pods never terminated; revert values and re-sync | Cluster stays 9.5.3; green health | `offpeak` | `make scenario-bad-tag` |
| **3** | **Stuck Health Mid-Upgrade** | Inject readiness failure or unassigned shard stall during roll | PostSync timeout; cluster health yellow/red | Terminate sync; revert scratch branch or proceed to restore | Cluster recovers to green | `offpeak` | `make scenario-mid-upgrade-fail` |
| **4** | **Version / Data Rollback** | Partial upgrade failure requiring retreat to 9.5.3 | In-place downgrade rejected by ES; mixed versions | **Disaster Recovery Restore**: Stand up fresh 9.5.3 cluster, restore Gate 0 snapshot from retained MinIO PVC | Doc counts match Gate 0 baseline $\pm 0$ | `pause` → `peak` | `make scenario-restore-rollback` |
| **5** | **Kibana-Only Failure** | Invalid `kibana.yml` or corrupted saved objects | Kibana CrashLoop; Elasticsearch healthy at 9.6.0 | Revert Kibana values; restore `.kibana*` feature-state from snapshot if needed | Kibana status available; dashboards load | `peak` | `make scenario-kibana-fail` |

### Rollback Mechanics: Config vs. Version/Data

Understanding the difference between configuration rollback and data rollback is vital:

#### 1. Configuration Rollback (`make rollback-config`)
Used when a desired configuration change fails before the data layer is permanently modified (e.g., Scenario 2 bad image tag or syntax error).
- **Action**: Git revert on the scratch branch and re-trigger Argo sync.
- **Why it works**: Elasticsearch never ran or upgraded index files to the newer Lucene version.

#### 2. Version / Data Rollback (`make rollback-restore`)
Used when Elasticsearch has already upgraded nodes and written data in the new version format.
> [!CAUTION]
> **Elasticsearch does NOT support in-place version downgrades.** Lucene indices and cluster metadata written by 9.6.0 cannot be read by 9.5.3 binaries. Simply changing Helm values back to `9.5.3` will cause node startup crashes.

- **Action**:
  1. Terminate the failed cluster.
  2. Deploy a fresh `Elasticsearch` CR pinned to `9.5.3`.
  3. Re-attach the existing MinIO S3 repository (safeguarded on the retained PVC).
  4. Restore indices from the Gate 0 snapshot.
  5. Repoint Kibana and application workloads.
  6. Validate document counts against the pre-upgrade baseline.

---

## Evidence Collection & Sample Publishing

During upgrade runs and scenario drills, diagnostic artifacts are recorded for auditing and post-mortems.

### Directory Roles

- **`docs/runs/<run-id>/`**: Raw, machine-generated evidence. **Gitignored** to keep credentials and local environment data out of source control.
- **`docs/samples/<run-id>/`**: Redacted, curated evidence runs **committed to git** for blog posts and architectural documentation.

### Standard Evidence Artifacts

Each run records:
- `run-meta.json`: Git commit SHA, branch name, timestamps, and target versions.
- `gate0-baseline-counts.json`: Document counts per index before upgrade.
- `post-counts.json`: Document counts after upgrade.
- `argocd-sync-result.txt`: Argo CD CLI sync output and wave progression.
- `verify-summary.txt`: Rollup of Gate 0 through Gate 4 verification checks.
- `scenario-<n>.md`: Detailed scenario execution log.

### Publishing a Curated Sample

To redact and promote a local run to `docs/samples/`:

```bash
make publish-sample RUN_ID="20261219-060000"
```

This scrubs hostnames, internal IPs, and passwords, producing clean artifacts suitable for public publication.

---

## Teardown & Cleanup

Clean up resources cleanly depending on your operational goal:

```bash
# Clean up local and remote scratch branches
make clean-scratch

# Delete the k3d cluster and remove generated runtime files
make teardown

# Full clean restart (teardown + generated state cleanup)
make reset

# Optional: Completely wipe retained MinIO PVC data
make minio-wipe
```

---

## In-Cluster Gitea vs. Optional Push-GitHub

### In-Cluster Gitea (Default)

For local development and workshops, GitOps runs entirely inside the k3d cluster using lightweight Gitea:
- Installed via `make gitea` with SQLite backend.
- Managed via `make gitea-repo`, which creates the `eck-gitops` repo, commits `main`, and generates a secure Argo CD repository credential Secret (`make argocd-repo-credentials`).
- **No external network access or Personal Access Tokens (PAT) required.**

### Optional GitHub Mirror (`make push-github`)

When ready to publish code or share curated evidence samples from `docs/samples/` with the public:

```bash
# Configure GITHUB_REPO_URL and GITHUB_TOKEN in .env
make push-github
```

This mirrors clean `main` commits and sample artifacts to GitHub while strictly ignoring runtime state and private runs.

---

## Go-Public Checklist

Before flipping this repository from private to public, execute this mandatory security and quality checklist from `docs/PLAN.md`:

- [ ] **1. Secret Scanning**: Run a full git history scan using Gitleaks:
  ```bash
  gitleaks detect --verbose
  ```
- [ ] **2. Git History Audit**: Spot-check commit patches for personal emails, usernames, or absolute host paths:
  ```bash
  git log -p | grep -E "(/Users/|/home/|@elastic\.co|@gmail\.com)"
  ```
- [ ] **3. Redaction Pass**: Verify that `README.md`, `docs/PLAN.md`, and all committed samples under `docs/samples/` contain only generic placeholders (`$REPO_ROOT`, `user@example.com`).
- [ ] **4. Gitignore Verification**: Confirm that `.gitignore` actively covers:
  - `.env` and `*.env`
  - `generated/` directory and kubeconfigs
  - `docs/runs/` raw execution evidence
  - Local credentials and certificates
- [ ] **5. Ephemeral Branch Cleanup**: Ensure no leftover `scratch/*` branches exist on local or remote remotes:
  ```bash
  make clean-scratch
  ```
- [ ] **6. Mirror to Public GitHub**: Run the mirror target to publish vetted commits:
  ```bash
  make push-github
  ```

---

## Makefile Target Reference

Run `make help` to inspect all available targets:

| Category | Target | Description |
|----------|--------|-------------|
| **Lifecycle** | `make up` | Full bootstrap through Gate 0 (cluster, ECK, Argo, MinIO, Gitea, data, app) |
| | `make teardown` | Delete k3d cluster and clean up generated files |
| | `make reset` | Execute teardown and prepare for fresh bootstrap |
| | `make preflight` | Host tool and RAM check; writes `generated/runtime.env` |
| | `make validate` | Validate that target container images exist on registries |
| **Stack Components** | `make cluster` | Create k3d cluster (idempotent) |
| | `make ingress` | Install ingress-nginx controller |
| | `make eck` | Deploy ECK CRDs, operator, and trial license |
| | `make argocd` | Install Argo CD |
| | `make gitea` | Install in-cluster Gitea instance |
| | `make gitea-repo` | Seed repository in Gitea, configure Argo secret, push `main` |
| | `make minio` | Install MinIO with retained PVC and S3 credentials |
| | `make minio-wipe` | Wipe retained MinIO PVC data for full reset |
| **Upgrades** | `make upgrade` | Execute minor upgrade (9.5.3 → 9.6.0) with automated sync and gates |
| | `make upgrade-gated` | Execute minor upgrade with interactive operator approval gates |
| | `make patch` | Execute patch upgrade (e.g. `PATCH_VERSION=9.5.4`) |
| | `make patch-gated` | Execute patch upgrade with interactive operator approval gates |
| | `make upgrade-status`| Show current upgrade phase and Argo CD sync status |
| | `make scratch-branch`| Create disposable scratch branch for an upgrade run |
| | `make clean-scratch` | Delete local and remote scratch branches |
| | `make upgrade-push`  | Bump values to target version and commit scratch branch |
| | `make upgrade-sync`  | Manual Argo CD app set, sync, and wait |
| | `make rollback-config`| Rollback config-only failure via git revert and sync |
| | `make rollback-restore`| Rollback version/data failure via snapshot restore to fresh cluster |
| **Snapshots & Gates**| `make gate0` | Configure SLM policy, take baseline snapshot, and run restore drill |
| | `make snapshot-take` | Execute on-demand snapshot to MinIO S3 |
| | `make snapshot-verify`| Verify latest snapshot status is `SUCCESS` and within policy SLA |
| | `make restore-drill` | Execute restore drill with doc-count validation and cleanup |
| | `make verify-gates`  | Run verification gates 0 through 4 across the cluster |
| | `make verify-smoke`  | Run search and index smoke test queries |
| **Scenarios** | `make scenario-happy` | Scenario 1: Happy-path minor upgrade (9.5.3 → 9.6.0) |
| | `make scenario-bad-tag` | Scenario 2: Upgrade with non-existent image tag |
| | `make scenario-mid-upgrade-fail` | Scenario 3: Failed verification / stuck health mid-upgrade |
| | `make scenario-restore-rollback` | Scenario 4: Version/data rollback via snapshot restore |
| | `make scenario-kibana-fail` | Scenario 5: Kibana-only failure and feature-state rollback |
| **Workload App** | `make app-deploy` | Deploy `search-demo` continuous application |
| | `make app-status` | Display application pod status and traffic mode |
| | `make app-stats` | Fetch real-time `/stats` JSON from application |
| | `make app-logs` | Stream logs from `search-demo` container |
| | `make traffic-peak` | Set traffic mode to `peak` (~30 writes/s, ~60 searches/s) |
| | `make traffic-offpeak` | Set traffic mode to `offpeak` (~3 writes/s, ~6 searches/s) |
| | `make traffic-pause` | Pause traffic for snapshot baselining |
| **Operations** | `make watch` | Live terminal dashboard of stack pods and Argo CD apps |
| | `make creds` | Print cluster credentials and service endpoints |
| | `make urls` | Print all ingress endpoints without passwords |
| | `make status` | Display cluster health, node versions, and sync state |
| | `make logs` | Tail ECK operator and Elasticsearch logs |
| | `make port-forward` | Establish offline port-forwards to ES, Kibana, and Argo CD |
| | `make tools-argocd` | Install or containerize `argocd` CLI |
| | `make tools-mc` | Install or containerize MinIO `mc` client |
| | `make publish-sample` | Redact `docs/runs/<run-id>` into `docs/samples/<run-id>` |
| | `make push-github` | Mirror clean `main` and curated samples to GitHub |
