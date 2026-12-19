# Blog Post Outline: GitOps Upgrades for Elasticsearch on Kubernetes with ECK and Argo CD

This outline defines the narrative structure, technical depth, diagrams, and code snippets for the technical blog post detailing the ECK GitOps upgrade workflow. Each section is explicitly mapped to repository files and anchors from [`docs/PLAN.md`](PLAN.md).

---

## Mapping Matrix: Blog Sections to Repository Anchors

| # | Blog Section | Plan Anchor ([`docs/PLAN.md`](PLAN.md)) | Primary Repository Files |
|---|--------------|-----------------------------------------|--------------------------|
| 1 | **Why GitOps for ECK Upgrades** | Executive summary, Architecture | `README.md`, `charts/eck-stack/` |
| 2 | **Prerequisites & Local Sizing** | Prerequisites, Resource guidance | `.env.example`, `scripts/preflight.sh`, `scripts/tools_*.sh` |
| 3 | **Private Repo & Argo CD Credentials** | Private repo now, Go-public checklist | `scripts/gitea_repo.sh`, `scripts/bootstrap_repo.sh`, `scripts/push_github.sh` |
| 4 | **Bootstrap from `main` (Zero to Running Stack)** | Local environment, Bootstrap on `main` | `Makefile` (`up`), `scripts/bootstrap_*.sh`, `scripts/app_setup.sh` |
| 5 | **Snapshots on Retained MinIO (Gate 0 Safety Net)** | Gate 0 — Pre-upgrade backup, MinIO & TLS | `scripts/install_minio.sh`, `scripts/slm_setup.sh`, `scripts/gate0.sh` |
| 6 | **The Minor Upgrade Story: 9.5.3 → 9.6.0** | Why 9.5.3 → 9.6.0, Sources consulted | `.env.example`, `scripts/validate_version.sh`, `charts/eck-stack/values.yaml` |
| 7 | **Scratch Branches & Manual Sync Policy** | Branching and GitOps wiring | `scripts/scratch_branch.sh`, `scripts/upgrade_sync.sh`, `argocd/` |
| 8 | **Guardrails in Motion: PreSync, Waves, & PostSync** | Upgrade flow and gates, Sync waves | `charts/eck-stack/templates/hooks/`, `scripts/verify_*.sh` |
| 9 | **Ingress Networking: sslip.io & Port-Forward Fallback** | Local environment (Access URLs) | `scripts/install_ingress.sh`, `charts/eck-stack/templates/ingress.yaml` |
| 10 | **Failure Drills & Chaos Scenarios (1–5)** | Failure and rollback scenarios | `scripts/scenario_*.sh`, `docs/APP_STRATEGY.md` |
| 11 | **The Hard Truth: No ES Downgrade, Snapshot Restore** | Scenario 4, Version/data rollback | `scripts/restore_rollback.sh`, `scripts/rollback_*.sh` |
| 12 | **Evidence Gathering: Gitignored Runs vs. Samples** | Verification evidence, Cleanup | `scripts/collect_evidence.sh`, `docs/samples/`, `.gitignore` |
| 13 | **References & Next Steps** | Sources consulted, Resolved decisions | `docs/PLAN.md` |

---

## Section 1: Why GitOps for ECK Upgrades

### Narrative Hook
Upgrading stateful distributed systems like Elasticsearch in production is frequently viewed as a high-stress operational event. Teams often rely on long checklists, ad-hoc shell scripts, or manual operator interventions. If something goes sideways mid-upgrade, unraveling the state of the cluster becomes a nightmare.

GitOps changes this paradigm by treating the cluster's state as code. By coupling **Elastic Cloud on Kubernetes (ECK)** with **Argo CD**, we achieve:
- **Declarative Releases**: Upgrades are expressed as pull requests modifying a single version string in Helm values.
- **Automated Verification Gates**: PreSync hooks validate preconditions before pods restart; PostSync hooks verify cluster health, shard allocation, and document counts before signaling completion.
- **Auditable History**: Every upgrade attempt is tracked in Git, tied to a reproducible run ID, with baseline and post-upgrade metrics recorded.

### Key Concepts
- **Division of Responsibility**:
  - **Argo CD**: Orchestrates release progression, branch reconciliation, and verification hooks.
  - **ECK Operator (3.5.0)**: Manages internal Kubernetes state, TLS certificate distribution, keystore secrets, and graceful sequential node restarts (upgrading nodes one by one while preserving quorum and shard availability).
- **Architecture Diagram**: Include the complete ASCII/flowchart architecture diagram showing in-cluster Gitea, Argo CD, ECK Operator, 3-node Elasticsearch cluster, Kibana, MinIO, and continuous search traffic.

---

## Section 2: Prerequisites and Local Sizing

### Narrative Hook
To ensure readers can reproduce this entire architecture locally without incurring cloud costs or requiring multi-node hardware, we use **k3d** (lightweight Kubernetes in Docker).

### Key Concepts & Resource Planning
- **Docker Resource Allocation**:
  - Host RAM recommended: **~23 GiB** (minimum **16 GiB**).
  - vCPUs: **8–11**.
- **Footprint Breakdown**:
  - **Primary Stack (~12 GiB)**: 3 Elasticsearch nodes (2 GiB JVM heap each = 6 GiB heap + container overhead), 1 Kibana instance, MinIO S3 object store, Argo CD, Gitea, and ingress-nginx.
  - **Disaster Recovery Budget (+4–6 GiB)**: Temporary headroom reserved for Scenario 4 (spinning up a parallel 9.5.3 cluster during snapshot restore drills).
- **Self-Bootstrapping Tooling**:
  - Readers do not need to install `argocd` or `mc` (MinIO Client) binaries on their host OS.
  - Show `make tools-argocd` and `make tools-mc` which automatically use Homebrew or containerized execution fallbacks.

---

## Section 3: Private Repository, In-Cluster Gitea, and Argo CD Credentials

### Narrative Hook
A common hurdle in building realistic GitOps demos is dependency on external Git providers. Needing GitHub Personal Access Tokens (PATs) or public repositories introduces credential leakage risks and breaks air-gapped environments.

### Implementation Details
- **In-Cluster Gitea**:
  - We deploy Gitea inside the k3d cluster (`make gitea`, `make gitea-repo`).
  - Gitea hosts the authoritative repository (`eck-gitops`) locally.
- **Argo CD Repository Secret Injection**:
  - Credentials are generated at runtime into `generated/gitea.env` (gitignored).
  - `make argocd-repo-credentials` injects the repository Secret into the `argocd` namespace without committing secrets to git.
- **The Go-Public Checklist**:
  - Explain the 6-step audit process required before publishing the repository:
    1. Gitleaks secret scan across git history (`gitleaks detect --verbose`).
    2. Commit log audit (`git log -p`) to scrub author emails and local file paths.
    3. Documentation redaction pass using `$REPO_ROOT` and placeholder emails.
    4. Strict `.gitignore` enforcement covering `generated/`, `.env`, and `docs/runs/`.
    5. Clean up ephemeral branches (`make clean-scratch`).
    6. Mirror vetted commits to GitHub via `make push-github`.

---

## Section 4: Bootstrap from `main` (Zero to Running Stack)

### Narrative Hook
How quickly can a developer or SRE stand up a production-like GitOps cluster from scratch? With a single target: `make up`.

### Technical Breakdown
Walk through the sequence of operations orchestrated by `make up`:
1. `preflight` & `validate`: Checks host hardware and verifies container image tags on Docker Hub / Elastic Registry.
2. `cluster` & `ingress`: Provisions k3d with host port mappings for `80` and `443` and sets up ingress-nginx. Every external service is routed by an sslip.io hostname.
3. `eck`: Installs ECK Operator 3.5.0 and enables the 30-day trial license for enterprise features (SLM, CCR, security).
4. `argocd` & `gitea`: Deploys GitOps and source control infrastructure.
5. `minio`: Sets up S3 storage with a retained PersistentVolumeClaim.
6. `bootstrap-argocd` & `bootstrap-data`: Applies the root Argo CD Application and ingests sample datasets (`orders-*`, `logs-*`).
7. `app-deploy`: Starts the continuous `search-demo` application.
8. `gate0`: Executes the pre-upgrade snapshot and restore drill.

### Monitoring Commands
Show how operators observe the system:
```bash
make watch    # Live terminal UI of pods and Argo CD sync status
make creds    # All ingress URLs and live passwords; writes generated/access.txt (0600)
make urls     # The same ingress endpoints without passwords
make status   # Cluster health and version check
```

---

## Section 5: Snapshots on Retained MinIO (Gate 0 Safety Net)

### Narrative Hook
"Rule 1 of stateful upgrades: If you haven't proven you can restore your backup, you don't have a backup."

In our GitOps pipeline, **Gate 0** is not just an advisory check; it is a blocking gate.

### Technical Deep-Dive
- **MinIO S3 Integration (`repository-s3`)**:
  - Elasticsearch 9.5+ requires HTTPS for S3 repositories. We establish in-cluster TLS by generating a local CA and mounting it into the Elasticsearch JVM truststore via `secureSettings` (`scripts/minio_secure_settings.sh`).
- **Storage Durability Across Cluster Deletion**:
  - MinIO's PVC is created with `helm.sh/resource-policy: keep`. Even if the `Elasticsearch` Custom Resource or stack namespace is deleted, the snapshot objects remain intact on disk.
- **The Restore Drill**:
  - Snapshot taken via Snapshot Lifecycle Management (SLM) policy `eck-gitops-critical`.
  - The restore drill script (`scripts/restore_drill.sh`) restores indices to temporary targets (`restored-*`), compares document counts against the live indices, asserts a $\pm 0$ document difference, and cleans up.

---

## Section 6: The Minor Upgrade Story: 9.5.3 → 9.6.0

### Narrative Hook
Why deliberately upgrade across a minor boundary (9.5.3 → 9.6.0) instead of a safe patch bump (9.5.3 → 9.5.4)?

### Architectural Rationale
- **Minor Line Significance**:
  - A minor version upgrade exercises deprecation logging (`GET _migration/deprecations`), index mapping validations, and rolling cluster state protocol changes.
- **Stack Compatibility**:
  - ECK 3.5.0 supports Elasticsearch and Kibana 8.x and 9.x.
  - Review the Elastic documentation compatibility matrix showing forward-compatibility of snapshots and index formats.
- **Rolling Upgrade Order on ECK**:
  - ECK enforces strict internal sequencing: master and data nodes are restarted one at a time, waiting for shard allocation to reach green/yellow status before taking down the next node.
  - Kibana is held until Elasticsearch has fully upgraded.

---

## Section 7: Disposable Scratch Branches and Manual Sync Policy

### Narrative Hook
In stateless GitOps, pushes to `main` often automatically sync to production. In stateful database management, unannounced automatic syncs can lead to unplanned downtime or split-brain risks during maintenance windows.

### Branching Architecture
```text
  main (9.5.3 baseline)
    │
    ├───► make scratch-branch ───► scratch/20261219-060000
    │                                │
    │                                ├── Bump version: "9.6.0"
    │                                ├── make upgrade-push
    │                                └── make upgrade-sync
    │                                      │ (Argo CD reconciles)
    │                                      ▼
    │                                Cluster upgraded to 9.6.0
    │                                      │
    ▼                                      ▼
  make clean-scratch ◄─────────────────────┘
```

### The Power of Manual Sync
- The Argo CD `Application` is deployed with **manual sync only** (`syncPolicy` without `automated`).
- Every upgrade requires an explicit command: `make upgrade-sync` (or the interactive `make upgrade-gated`).
- Operators retain complete control over maintenance windows while benefiting from Git-backed auditability.

---

## Section 8: Guardrails in Motion: PreSync, Waves, & PostSync

### Narrative Hook
How does GitOps prevent an operator from triggering an upgrade when the cluster is unhealthy or missing a recent backup?

### Argo CD Sync Waves & Hooks
Highlight the manifest lifecycle configured in `charts/eck-stack/templates/`:

1. **PreSync Hook (Wave 0)**:
   - Pod runs `scripts/upgrade_preflight.sh`.
   - Validates target image tags exist on Docker registries (`validate_version.sh`).
   - Asserts cluster health is `green` and `relocating_shards == 0`.
   - Verifies that a successful Gate 0 snapshot was completed within the SLA window.
   - If any check fails, the sync aborts *before* any Custom Resource manifests are applied.
2. **Sync Wave 10**:
   - Applies the upgraded `Elasticsearch` CR. ECK detects the `spec.version` change and commences the rolling restart.
3. **Sync Wave 20**:
   - Applies the upgraded `Kibana` CR. ECK upgrades Kibana once Elasticsearch is ready.
4. **PostSync Hook (Wave 30)**:
   - Pod runs post-upgrade validation.
   - Asserts all 3 nodes report version `9.6.0` (`GET _nodes/version`).
   - Asserts cluster health is `green`.
   - Asserts document counts match the pre-upgrade baseline.
   - Executes search and index smoke tests against `orders` and `logs-*`.
   - Confirms Kibana `/api/status` is healthy.

---

## Section 9: Ingress Networking: sslip.io & Port-Forward Fallback

### Narrative Hook
How do developers and automated tests connect to in-cluster services without modifying `/etc/hosts` or configuring external DNS providers?

### DNS & Ingress Strategy
- **Wildcard Ingress with sslip.io**:
  - `ingress-nginx` is bound to the host IP (defaulting to `127-0-0-1.sslip.io` on macOS/Linux).
  - Routes traffic to:
    - `https://es01.127-0-0-1.sslip.io`
    - `https://kb01.127-0-0-1.sslip.io`
    - `http://gitea.127-0-0-1.sslip.io`
- **Offline / Air-Gapped Fallback**:
  - In environments where DNS resolution for `sslip.io` is blocked, `make port-forward` establishes background port-forwards to `localhost:9200` (ES), `localhost:5601` (Kibana), and `localhost:8080` (Argo CD).

---

## Section 10: Failure Drills & Chaos Scenarios (1–5)

### Narrative Hook
A GitOps workflow is only as good as its response to failure. We intentionally break the upgrade in five distinct ways to prove resilience.

### Scenario Walkthrough
Detail each scenario with trigger, detection, recovery, and Makefile target:

1. **Scenario 1: Happy-Path Upgrade (`make scenario-happy`)**
   - Clean 9.5.3 → 9.6.0 bump under `offpeak` traffic.
2. **Scenario 2: Bad Image Tag (`make scenario-bad-tag`)**
   - Version set to `9.6.99-nonexistent`. Pods enter `ImagePullBackOff`.
   - Argo CD reports sync degraded.
   - Recovery: Configuration rollback via `git revert` and re-sync (`make rollback-config`).
3. **Scenario 3: Stuck Health Mid-Upgrade (`make scenario-mid-upgrade-fail`)**
   - Readiness probes fail mid-roll. PostSync hook times out.
   - Recovery: Cancel sync, inspect shard routing, revert or repair.
4. **Scenario 4: Catastrophic Version / Data Failure (`make scenario-restore-rollback`)**
   - Cluster upgraded partially but corrupted or incompatible.
   - Recovery: Disaster recovery snapshot restore into a fresh cluster.
5. **Scenario 5: Kibana-Only Failure (`make scenario-kibana-fail`)**
   - Invalid `kibana.yml` or saved object migration failure. ES remains green at 9.6.0.
   - Recovery: Revert Kibana values; restore `.kibana*` feature-state from snapshot.

### Application Traffic Behavior
- Explain how `search-demo` runs during these drills:
  - `peak` (~30 writes/s, ~60 searches/s) during active load.
  - `offpeak` (~3 writes/s, ~6 searches/s) during rolling upgrades to avoid saturation.
  - `pause` during snapshot baselining.

---

## Section 11: The Hard Truth: No ES Downgrade, Snapshot Restore

### Narrative Hook
The most dangerous assumption in Kubernetes database management: "If the upgrade fails, we can just `helm rollback` or `git revert` the version tag back to 9.5.3."

### Why In-Place Downgrades Are Impossible
- **Lucene Index Format Immutability**:
  - When Elasticsearch 9.6.0 starts, it upgrades Lucene index metadata and cluster state.
  - Older binaries (9.5.3) cannot open or parse index files written by newer minor/major releases. An in-place downgrade will cause Elasticsearch pods to crash on startup with `IndexFormatTooNewException`.

### The True Disaster Recovery Flow
Walk through the steps automated by `make rollback-restore` (`scripts/restore_rollback.sh`):

```mermaid
sequenceDiagram
  autonumber
  actor Op as Operator / Makefile
  participant K8s as Kubernetes API
  participant MinIO as MinIO S3 (Retained PVC)
  participant NewES as Fresh ES 9.5.3 Cluster
  participant KB as Kibana

  Note over Op,K8s: Upgrade 9.6.0 failed irrecoverably
  Op->>K8s: Delete failed Elasticsearch CR (es01)
  Note over MinIO: Snapshots survive on retained PVC
  Op->>K8s: Deploy fresh Elasticsearch CR (es01-rollback) at 9.5.3
  Op->>NewES: Re-register repository-s3 pointing to MinIO
  Op->>NewES: Execute restore from Gate 0 snapshot
  NewES->>MinIO: Pull indices (logs-*, orders-*, .kibana*)
  Op->>NewES: Validate document counts match baseline ±0
  Op->>KB: Repoint Kibana to es01-rollback
  Op->>Op: Green health restored at 9.5.3
```

---

## Section 12: Evidence Gathering: Gitignored Runs vs. Samples

### Narrative Hook
In enterprise operations, every production upgrade must produce an audit trail. How do we collect rich diagnostic logs without polluting source control with gigabytes of raw metrics?

### Two-Tier Evidence Architecture
- **Raw Execution Runs (`docs/runs/<run-id>/`)**:
  - Generated locally on every `make upgrade` or scenario run.
  - Contains complete API dumps, curl outputs, timing logs, and document count tables.
  - **Gitignored**: Never committed to Git.
- **Curated Public Samples (`docs/samples/<run-id>/`)**:
  - Generated via `make publish-sample RUN_ID="<run-id>"`.
  - Automatically redacts sensitive tokens, host IP addresses, and local system paths.
  - **Committed to Git**: Serves as real-world proof and visual artifacts for the blog post.

---

## Section 13: References and Next Steps

### References & Elastic Documentation
- [Elastic Cloud on Kubernetes (ECK) Documentation](https://www.elastic.co/guide/en/cloud-on-k8s/current/index.html)
- [ECK Stack Compatibility Matrix](https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s#stack-compatibility)
- [Plan an Upgrade in Elasticsearch](https://www.elastic.co/docs/deploy-manage/upgrade/plan-upgrade)
- [Prepare to Upgrade Elasticsearch](https://www.elastic.co/docs/deploy-manage/upgrade/prepare-to-upgrade)
- [Rolling Upgrades on ECK](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/upgrade-on-eck)
- [Snapshot and Restore in Elasticsearch](https://www.elastic.co/docs/deploy-manage/tools/snapshot-and-restore)
- [Roll Back Kibana](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/kibana-roll-back)

### Future Post Ideas
- **Major Version Upgrade (8.19.latest → 9.x)**: Remediation workflows with Upgrade Assistant.
- **Multi-Region Cross-Cluster Replication (CCR)**: Combining GitOps with active-active bidirectional disaster recovery (`../eck-ha-dr`).
