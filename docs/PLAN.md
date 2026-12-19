# ECK GitOps upgrade demo — implementation plan

Blog-ready GitOps workflow for upgrading Elasticsearch and Kibana on Elastic Cloud on Kubernetes (ECK): **GitHub → Helm values → Argo CD → ECK CRs**, with gated verification, failure drills, and snapshot-based rollback. **No implementation in this document**—only the build plan.

## Executive summary

| Item | Choice |
|------|--------|
| **Upgrade story** | **9.5.3 → 9.6.0** (minor within major **9.x**, not a patch-only pin) |
| **ECK operator** | **3.5.0** (install via Makefile; bump only if [stack compatibility](https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s#stack-compatibility) requires) |
| **Local cluster** | **k3d** only |
| **GitOps** | In-cluster **Gitea** → Argo CD `Application` → thin Helm chart `charts/eck-stack` |
| **Argo sync** | **Manual** sync only (`syncPolicy` without automation; operator runs `make upgrade-sync`) |
| **Branch model** | `main` bootstraps; **`scratch/<run-id>`** is what Argo CD syncs for upgrades |
| **Snapshots** | SLM + **MinIO** (`repository-s3`) in k3d; data on **retained PVC** (survives ES CR / cluster recreation) |
| **Topology** | **3** Elasticsearch nodes (all roles), **1** replica per index, **1** Kibana |
| **Access** | **ingress-nginx** + **sslip.io** (default); port-forward documented as offline fallback |
| **Evidence** | Raw runs under `docs/runs/<run-id>/` (**gitignored**); one redacted sample under `docs/samples/` for the blog |

### Why 9.5.3 → 9.6.0 (minor upgrade)

- Demonstrates a **minor-line** Stack upgrade (9.**5** → 9.**6**), not a patch bump (9.5.3 → 9.5.5). Patch-only upgrades understate operational risk compared with crossing a minor boundary while staying on major 9.x.
- **ECK 3.5.0** supports Elasticsearch/Kibana **8+ and 9+** ([ECK supported versions](https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s#stack-compatibility)). **9.5.3** matches `../eck-ha-dr` (`.env.example`: `ES_VERSION=9.5.3`, `ECK_VERSION=3.5.0`) for Makefile/script reuse without using that repo as the upgrade target version.
- **9.6.x** is the next minor in Elastic’s 9.x line ([remote cluster version table](https://www.elastic.co/docs/deploy-manage/remote-clusters/eck-remote-clusters-landing) documents 9.6 alongside 9.5). Pin **`9.6.0`** at planning time; at implementation, re-check the support matrix and prefer the latest **9.6.x** patch if newer patches are listed.
- **Upgrade within major:** [Upgrade Assistant](https://www.elastic.co/docs/deploy-manage/upgrade/prepare-to-upgrade/upgrade-assistant) states deprecated settings need remediation for **major** upgrades only—e.g. 9.0.0 → 9.5.5 is supported without mandatory Assistant steps. Preflight still runs `GET _migration/deprecations` for narrative completeness.
- **Rolling upgrade on ECK:** bump `spec.version` on Elasticsearch then Kibana; ECK orders ES before Kibana ([Upgrade on ECK](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/upgrade-on-eck)).
- **Snapshot / restore for rollback:** You cannot restore a snapshot **to an older** Elasticsearch version ([Snapshot and restore](https://www.elastic.co/docs/deploy-manage/tools/snapshot-and-restore)). Indices created on **9.x** are compatible for restore **forward** within the 9.x line documented in the same guide (compatibility table through **9.5.5** restore targets; forward restore from a 9.5.3 snapshot into a **fresh 9.5.3** rollback cluster matches scenario 4). Re-validate the live compatibility table when 9.6.x images ship.
- **Optional future post:** major **8.19.latest → 9.x** ([Prepare to upgrade](https://www.elastic.co/docs/deploy-manage/upgrade/prepare-to-upgrade)).

### Sources consulted (upgrade path)

| Source | Used for |
|--------|----------|
| [Plan an upgrade](https://www.elastic.co/docs/deploy-manage/upgrade/plan-upgrade) | Overall sequencing |
| [Prepare to upgrade Elasticsearch](https://www.elastic.co/docs/deploy-manage/upgrade/prepare-to-upgrade) | Preflight, breaking changes |
| [Upgrade on ECK](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/upgrade-on-eck) | CR/Helm version bump, ECK ordering |
| [ECK stack compatibility](https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s#stack-compatibility) | ECK 3.5.0 ↔ Stack 9.x |
| [Snapshot and restore](https://www.elastic.co/docs/deploy-manage/tools/snapshot-and-restore) | SLM, no downgrade restore, index compatibility |
| [Roll back Kibana](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/kibana-roll-back) | Kibana-only rollback via feature state |
| [Remote clusters version table](https://www.elastic.co/docs/deploy-manage/remote-clusters/eck-remote-clusters-landing) | 9.5 / 9.6 minor lines in support matrix |

---

## Architecture

```mermaid
flowchart LR
  subgraph git [Git - in-cluster Gitea]
    MAIN[main - bootstrap + docs]
    SCRATCH[scratch/run-id - Helm values bump]
  end
  subgraph ci [Local gates]
    MAKE[Makefile - same checks as hooks]
  end
  subgraph k8s [k3d cluster]
    ARGO[Argo CD - manual sync]
    ECK[ECK operator]
    ES[Elasticsearch CR - 3 nodes]
    KB[Kibana CR]
    MINIO[MinIO S3 - retained PVC]
  end
  DEV[Operator] -->|push scratch| SCRATCH
  SCRATCH --> ARGO
  MAIN -->|seed App + chart| ARGO
  ARGO -->|PreSync hooks| MAKE
  ARGO -->|Helm render| ES
  ARGO -->|Helm render| KB
  ECK --> ES
  ECK --> KB
  MAKE -->|verify APIs| ES
  ES -->|SLM snapshots| MINIO
  ARGO -->|PostSync hooks| MAKE
```

### Upgrade sequence (happy path)

```mermaid
sequenceDiagram
  participant Op as Operator
  participant Git as Git scratch branch
  participant Argo as Argo CD
  participant ECK as ECK operator
  participant ES as Elasticsearch
  participant KB as Kibana

  Op->>Op: Bootstrap gate0 SLM + restore drill
  Op->>Git: Bump chart values 9.5.3 to 9.6.0
  Op->>Argo: Manual sync eck-gitops
  Argo->>Argo: PreSync preflight + fresh snapshot
  Argo->>ECK: Sync wave 10 Elasticsearch
  ECK->>ES: Rolling upgrade 3 nodes
  Argo->>ECK: Sync wave 20 Kibana
  ECK->>KB: Upgrade Kibana
  Argo->>Argo: PostSync verification Job
  Op->>Op: Local verify-gates + evidence to docs/runs
```

---

## Repo layout (target)

```text
eck-gitops/
├── Makefile                 # help, up, upgrade-*, verify-*, tooling installers
├── .env.example             # ES_VERSION_FROM/TO, ECK_VERSION, CLUSTER_NAME, RUN_ID, …
├── charts/
│   └── eck-stack/           # thin Helm: Elasticsearch + Kibana CRs, hooks, sync waves
│       ├── Chart.yaml
│       ├── values.yaml      # version one-line bump; nodeSets; hooks toggles
│       └── templates/
│           ├── elasticsearch.yaml
│           ├── kibana.yaml
│           ├── ingress.yaml # default sslip.io hosts
│           ├── hooks/
│           │   ├── presync-job.yaml   # preflight + fresh snapshot check
│           │   └── postsync-job.yaml  # post-upgrade verification
│           └── argocd-sync-waves.yaml # wave annotations
├── argocd/
│   ├── project.yaml
│   └── application.yaml.tpl
├── scripts/
│   ├── common.sh
│   ├── preflight.sh
│   ├── validate_version.sh
│   ├── create_cluster.sh
│   ├── install_ingress.sh
│   ├── install_eck.sh
│   ├── install_argocd.sh
│   ├── install_minio.sh
│   ├── bootstrap_repo.sh           # Argo repo Secret from env (never commit PAT)
│   ├── bootstrap_data.sh
│   ├── slm_setup.sh
│   ├── snapshot_take.sh
│   ├── snapshot_verify.sh
│   ├── restore_drill.sh
│   ├── restore_rollback.sh         # scenario 4 fresh CR + restore
│   ├── upgrade_preflight.sh
│   ├── upgrade_prepare.sh
│   ├── scratch_branch.sh
│   ├── clean_scratch.sh
│   ├── verify_gate0.sh … verify_gate4.sh
│   ├── verify_smoke.sh
│   ├── scenario_*.sh
│   ├── collect_evidence.sh
│   └── teardown.sh
├── manifests/
│   └── k3d-sandbox.yaml.tpl
├── generated/               # gitignored
└── docs/
    ├── PLAN.md
    ├── samples/             # one curated redacted run committed for blog
    └── runs/                # gitignored per-run evidence
```

**Convention reuse from `../eck-*`:** `SHELL := /bin/bash`, `-include .env`, `help` via `awk`/`grep`, `generated/runtime.env`, `scripts/common.sh` (`retry`, `es_api`, `wait_for_es`), sslip.io ingress pattern from `../eck-ha-dr`.

### Private repo now, public later

| Rule | Implementation |
|------|----------------|
| No secrets in git | `.env`, kubeconfigs, PATs gitignored; Argo uses `Repository` credentials from a **Kubernetes Secret** created by `make argocd-repo-credentials` |
| No personal paths or emails | Scripts use `$REPO_ROOT`; README uses placeholders |
| **Go public checklist** (before `public` flip) | (1) `gitleaks` / secret scan on full history, (2) `git log -p` spot-check for emails/paths, (3) README + `docs/samples/` redaction pass, (4) confirm `.gitignore` covers `docs/runs/` and `generated/`, (5) remove any scratch branches from remote, (6) run `make push-github` to mirror main + docs/samples to GitHub |

---

## Local environment (Makefile)

### Live-watch
To monitor the state of the cluster, applications, and pipelines, use `make watch`.
Relevant URLs available during the run:
- **Gitea**: `http://gitea-http.gitea.svc.cluster.local:3000` (or its ingress/port-forward URL)
- **Argo CD**: `https://localhost:8080` (or via ingress)
- **Kibana**: `https://kibana.<k3d-ip>.sslip.io` (or via port-forward)

### Components

| Component | Purpose | Pattern source |
|-----------|---------|----------------|
| k3d | 1-server + agents, `local-path` SC, port maps as needed | `../eck-scale/scripts/create_cluster.sh` |
| ingress-nginx | Default HTTPS to ES/KB via sslip.io | `../eck-ha-dr/scripts/install_ingress.sh` |
| ECK 3.5.0 | CRDs + operator + trial license | `../eck-ha-dr/scripts/install_eck.sh` |
| Argo CD | GitOps; **manual sync** | new `install_argocd.sh` |
| MinIO | In-cluster S3 for `repository-s3`; **PVC not tied to ES CR lifecycle** | new `install_minio.sh` + retained PVC / separate namespace |
| Helm | Local `helm template`; Argo uses same chart | — |

### MinIO and TLS

- **Repository type:** `repository-s3` pointing at in-cluster MinIO.
- **Transport:** **HTTPS** with a demo CA trusted via ECK `secureSettings` (keystore truststore entry), matching production posture and avoiding cleartext credential exposure on the pod network. Plain HTTP remains a documented dev-only fallback if TLS wiring blocks a workshop.
- **Durability:** MinIO Helm/manifest uses a **PersistentVolumeClaim** with `helm.sh/resource-policy: keep` (or equivalent) so deleting/recreating the `Elasticsearch` CR or stack namespace **does not** delete snapshot objects—required for scenario 4 (fresh ES cluster, same bucket).

### Resource guidance

Host: **~23 GiB** Docker RAM, **11** CPUs (planning assumption).

| Footprint | Rough RAM | Notes |
|-----------|-----------|--------|
| Primary stack (3× ES + KB + MinIO + ingress + Argo + ECK) | **~12 GiB** | 3 ES nodes, 2 GiB JVM each; 4 Gi PVC per node; 1 replica on demo indices |
| Scenario 4 **rollback cluster** (extra ES at **9.5.3**) | **+4–6 GiB** while active | Minimal 1-node or 3-node restore CR; tear down after validation |
| Headroom | remainder | For k3d control plane and hook Jobs |

- ES: **3** nodes, single `nodeSet`, `node.roles: [master, data, ingest]`, `count: 3`, **1** replica on `logs-*`, `orders-*`.
- Access URLs written to `generated/runtime.env` as `https://es01.<HOST_IP_DASHED>.sslip.io` / `kb01.<HOST_IP_DASHED>.sslip.io` (same pattern as `../eck-ha-dr`). **`make creds`** prints hosts; **`make port-forward`** documented for air-gapped use.

### `CLUSTER_NAME` default

`eck-gitops` → kubectl context `k3d-eck-gitops`.

### Tooling not assumed installed

`argocd` CLI and MinIO Client (`mc`) are **not** required on the host beforehand. Makefile provides:

| Target | Purpose |
|--------|---------|
| `tools-argocd` | Install `argocd` via **brew** if missing, or run via **container** (`quay.io/argoproj/argocd` pattern) |
| `tools-mc` | Install `mc` via brew or run `minio/mc` container against cluster Service |
| `argocd-login` | Port-forward + login using bootstrap admin secret |

---

## Branching and GitOps wiring

### Roles

| Branch | Role |
|--------|------|
| `main` | Chart at **9.5.3**, Argo `Application`/`AppProject`, bootstrap scripts, `docs/samples/`, scenario definitions |
| `scratch/<run-id>` | Disposable; **Helm value changes** (target version, scenario toggles); Argo `targetRevision` |

### Bootstrap on `main` (once per fresh cluster)

```bash
make preflight validate cluster ingress eck argocd minio argocd-repo-credentials bootstrap-argocd bootstrap-data gate0
```

`bootstrap-argocd` applies `argocd/project.yaml`, renders `argocd/application.yaml.tpl` with `RUN_ID`, initial revision **`main`** (stack at 9.5.3), **manual** sync to seed cluster.

### Start an upgrade run

```bash
export RUN_ID="$(date +%Y%m%d-%H%M%S)"
make scratch-branch RUN_ID="$RUN_ID"
```

One-line version bump in `charts/eck-stack/values.yaml`:

```yaml
elasticsearch:
  version: "9.6.0"   # was 9.5.3
kibana:
  version: "9.6.0"
```

```bash
git add charts/eck-stack/
git commit -m "upgrade: stack 9.5.3 -> 9.6.0 (run ${RUN_ID})"
git push -u origin "scratch/${RUN_ID}"
```

### Manual sync (production-style for demo)

```bash
make upgrade-sync RUN_ID="$RUN_ID"
# wraps: argocd app set --revision scratch/${RUN_ID}; argocd app sync --prune; argocd app wait
```

`Application` spec: **no** `syncPolicy.automated`; hooks enforce gates. Each upgrade is an explicit operator action (workshop-safe).

---

## Gate 0 — Pre-upgrade backup (bootstrap)

| Step | Action | Pass | Fail |
|------|--------|------|------|
| G0.1 | Register `minio-s3` (`repository-s3` + `secureSettings`) | `_snapshot/minio-s3` OK | API error |
| G0.2 | SLM policy `eck-gitops-critical` for `logs-*`, `orders-*`, `.kibana*` | Policy active | SLM error |
| G0.3 | Execute policy / take snapshot | `SUCCESS` | `FAILED` |
| G0.4 | Baseline `_cat/indices`, doc counts, cluster UUID | JSON in `docs/runs/<run-id>/` | — |
| G0.5 | **Restore drill** to `restored-<run-id>-*` or isolated restore CR | Doc counts match ±0 | Mismatch / red |
| G0.6 | Cleanup restore-test resources | Clean | Leftover indices |

**Evidence:** `docs/runs/<run-id>/gate0-*.json` (gitignored); summarized artifact copied to `docs/samples/` after redaction.

---

## Upgrade flow and gates (Argo hooks + local mirrors)

Hooks duplicate logic also exposed as Make targets for local debugging (`make upgrade-preflight`, `make verify-gates`).

### PreSync hook (before sync applies new manifests)

| Check | Pass | Fail |
|-------|------|------|
| Target images exist (`validate_version.sh`) | ES + KB tags on registry | Abort sync |
| ECK ↔ Stack matrix | 3.5.0 supports target 9.6.x | Stop; upgrade ECK first |
| Cluster health | `green` (yellow documented if explainable) | `red` |
| `relocating_shards` | `0` | >0 |
| **Fresh snapshot** | SLM success within policy window OR on-demand snapshot < N minutes | Stale / failed snapshot |
| Deprecations | No **critical** blockers for target minor | Critical items |
| Git / Argo | scratch revision matches intent; no `ComparisonError` | Unexplained OutOfSync |

Hook annotation: `argocd.argoproj.io/hook: PreSync`, wave `0`.

### Sync waves (manifest apply order)

| Resource | Wave |
|----------|------|
| Elasticsearch CR | `10` |
| Kibana CR | `20` |

ECK still enforces ES-before-Kibana internally ([Upgrade on ECK](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/upgrade-on-eck)).

### PostSync hook (verification)

| Check | Pass | Fail |
|-------|------|------|
| ES `status.version` == **9.6.0** all nodes | Uniform | Mixed / stuck |
| Cluster health | `green` within timeout | yellow/red |
| Kibana `status.version` == **9.6.0** | Available | Progressing / CrashLoop |
| `GET _nodes/version` | All target | Drift |
| Doc counts vs gate0 baseline | Match on aliases | Drift |
| Index + search smoke | OK | 4xx/5xx |
| Kibana `GET /api/status` | available/green | down |

Hook: `PostSync`, wave `30`.

### Prepare step (optional, local only)

`upgrade_prepare.sh` (allocation primaries, shard table snapshot) — run via `make upgrade-prepare` before `upgrade-sync`; not required inside PreSync for the minimal demo unless time allows.

---

## Search application and traffic profile

A continuous search and indexing application simulates production load during the upgrade. See [docs/APP_STRATEGY.md](APP_STRATEGY.md) for details.

- **What the app does**: Continuously executes writes (to a data stream) and searches (against an alias) with configurable traffic modes.
- **Index/ILM/shard strategy**: Uses 1-replica backing indices for resilience. Managed via ILM to handle rollover and retention without manual intervention.
- **Off-peak policy**: Before triggering an upgrade sync, traffic is explicitly switched to an `offpeak` profile (low but non-zero operations) to prove resilience without drowning the cluster.
- **Resilience expectations**: During the node restarts, some operations may fail or timeout. The application handles retries where possible. Upgrades are considered successful if near-zero unrecoverable failures occur and overall error rates remain below `APP_MAX_FAIL_PCT` (default 1%).

## Failure and rollback scenarios

Build order: **(1)–(4) core**; **(5) last**.

| ID | Scenario | Trigger | Detection | Rollback | Validation | Traffic |
|----|----------|---------|-----------|----------|------------|---------|
| **1** | Happy-path minor upgrade | Bump **9.5.3→9.6.0**, manual sync | PreSync + PostSync green | N/A | Full evidence; sample in `docs/samples/` | offpeak |
| **2** | Bad image tag | `elasticsearch.version: 9.6.99-nonexistent` | ImagePullBackOff; sync Degraded | **Config:** `git revert` on scratch + manual re-sync; ES never reached bad version | Argo Healthy; ES still **9.5.3** | offpeak |
| **3** | Failed verification / stuck yellow mid-upgrade | Scenario script throttles CPU or breaks readiness during roll | PostSync fail; health yellow/red timeout | Terminate sync; revert Git to last good values; re-sync. If cluster unsafe: scenario **4** | Green or proceed to restore path | offpeak |
| **4** | Version / data rollback | Forced partial upgrade; in-place downgrade attempted (fails) | ES rejects downgrade; mixed versions | **Cannot in-place downgrade ES.** New `Elasticsearch` CR at **9.5.3**, **restore gate0 snapshot** from MinIO PVC, repoint Kibana; delete failed cluster | **Doc-count validation** vs baseline | pause (during snapshot), then peak |
| **5** | Kibana-only failure | Bad KB image or broken `kibana.yml` values; ES at **9.6.0** | KB crash; ES green | Revert KB values + sync; if saved-object migration broke, [feature-state rollback](https://www.elastic.co/docs/deploy-manage/upgrade/deployment-or-cluster/kibana-roll-back) from snapshot, KB version aligned with ES | KB green; dashboards load | peak |

**Blog narrative:** Git revert fixes **desired configuration** when the cluster never adopted a bad binary; **version retreat** needs a **fresh** Elasticsearch cluster at the older minor and **snapshot restore** (MinIO data survived recreation).

---

## Makefile targets (planned)

| Target | Purpose |
|--------|---------|
| `help` | Targets with `##` descriptions |
| `preflight` / `validate` | Tools, RAM, image tags |
| `cluster` / `ingress` / `eck` / `argocd` / `minio` | Stack install |
| `tools-argocd` / `tools-mc` | Install or container-wrap CLIs |
| `argocd-repo-credentials` | Create Argo Gitea repo Secret from env (not committed) |
| `push-github` | Mirror main + docs/samples to GitHub |
| `argocd-login` | CLI login via port-forward |
| `up` | Full bootstrap through `gate0` |
| `bootstrap-argocd` / `bootstrap-data` | GitOps + demo data |
| `gate0` | SLM, snapshot, restore drill |
| `scratch-branch` / `clean-scratch` | Scratch lifecycle |
| `upgrade-preflight` / `upgrade-prepare` | Local mirrors of PreSync / prepare |
| `upgrade-push` | Bump values to `ES_VERSION_TO`, commit scratch |
| `upgrade-sync` | Manual `argocd app set` + `sync` + `wait` |
| `upgrade` | preflight → prepare → push → sync → verify |
| `verify-gates` / `verify-gate0`…`verify-gate4` / `verify-smoke` | Evidence scripts |
| `scenario-happy` | Scenario 1 |
| `scenario-bad-tag` | Scenario 2 |
| `scenario-mid-upgrade-fail` | Scenario 3 |
| `scenario-restore-rollback` | Scenario 4 |
| `scenario-kibana-fail` | Scenario 5 (implemented last) |
| `port-forward` | Offline ES/KB access |
| `creds` / `status` / `logs` | Ops helpers |
| `teardown` / `reset` | Cluster lifecycle |
| `publish-sample` | Redact `docs/runs/<run-id>` → `docs/samples/<run-id>` |

---

## Verification evidence

| Location | Role |
|----------|------|
| `docs/runs/<run-id>/` | Full raw gate output (**gitignored**) |
| `docs/samples/<run-id>/` | Curated, redacted subset **committed** for blog |

| Artifact | Produced by |
|----------|-------------|
| `run-meta.json` | versions, git SHA, branches, timestamps |
| `gate0-baseline-counts.json` / `post-counts.json` | Gates 0, PostSync |
| `argocd-sync-result.txt` | `upgrade-sync` |
| `scenario-<n>.md` | Scenario scripts |
| `verify-summary.txt` | PASS/FAIL rollup |

---

## Cleanup

| Resource | Action |
|----------|--------|
| Scratch branch | `make clean-scratch` |
| k3d cluster | `make teardown` |
| MinIO PVC | **Retained** by design for snapshot survival; optional `make minio-wipe` for full reset |
| Restore-test CR (scenario 4) | Script teardown after validation |
| `generated/` | `reset` removes; gitignored |

---

## Work breakdown (Cursor workers)

| # | Task | Files | Done criteria | Deps | ‖ |
|---|------|-------|---------------|------|---|
| W1 | Makefile + `.env.example` + `common.sh` | root, `scripts/common.sh` | `make help`; `ES_VERSION_FROM=9.5.3`, `TO=9.6.0` | — | ‖ |
| W2 | k3d + ingress + preflight/validate | `manifests/`, scripts | `make cluster ingress` | W1 | ‖ |
| W3 | ECK install | `install_eck.sh` | `make eck` | W2 | |
| W4 | MinIO + retained PVC + S3 repo secrets | `install_minio.sh`, manifests | Snapshots survive ES CR delete | W2 | ‖ |
| W5 | Helm `eck-stack` (3-node, ingress default) | `charts/eck-stack/**` | Renders ES+KB **9.5.3** | W1 | ‖ |
| W6 | Argo CD + Gitea credential target | `install_argocd.sh`, `bootstrap_repo.sh`, `argocd/*` | Manual sync from `main` | W3, W5 | |
| W7 | SLM + gate0 + restore drill | `slm_*.sh`, `restore_drill.sh` | `make gate0` | W4, W6 | |
| W8 | Data bootstrap | `bootstrap_data.sh` | 1 replica indices | W6 | ‖ |
| W9 | Scratch branch automation | `scratch_branch.sh`, `clean_scratch.sh` | push/clean | W1 | ‖ |
| W10 | Preflight/prepare scripts | `upgrade_*.sh` | Parity with PreSync checks | W7, W8 | |
| W11 | PreSync + PostSync hooks + sync waves | `charts/.../hooks/*` | Waves 10/20; hook pass/fail | W5, W6 | ‖ |
| W12 | verify-gates + smoke | `verify_*.sh` | PostSync parity locally | W11 | |
| W13 | Scenarios **1–4** | `scenario_*.sh`, `restore_rollback.sh` | Table scenarios 1–4 | W12 | |
| W14 | Scenario **5** (Kibana) | `scenario_kibana_fail.sh` | Feature-state doc path | W13 | |
| W15 | Evidence + `docs/samples` publisher | `collect_evidence.sh`, `publish-sample` | gitignore runs; sample committed | W12 | ‖ |
| W16 | README + go-public checklist + blog outline | `README.md`, `docs/BLOG_OUTLINE.md` | Ingress default; manual sync | W14 | |
| W17 | Plan review | `docs/PLAN.md` | Decisions reflected | W1–W16 | |
| I1 | App and traffic scripts | `scripts/traffic.sh`, `app_setup.sh` | Builds traffic simulation app | - | |
| I2 | Wire traffic into gates | `scripts/upgrade*.sh`, `verify*.sh` | Snapshot pre/post, offpeak gates | I1 | |

**Phases:** A (W1,W2,W5,W9) ‖ → B (W3,W4,W6) → C (W7,W8,W10,W11) ‖ → D (W12–W15) → E (W14 after W13) → F (W16–W17).

---

## Blog / doc outline (mapped to repo sections)

| Blog section | Plan anchor |
|--------------|-------------|
| Why GitOps for ECK upgrades | Executive summary, architecture |
| Prerequisites | k3d, Docker RAM, `tools-argocd` / `tools-mc` |
| Private repo + Argo credentials | Go-public checklist, `argocd-repo-credentials` |
| Bootstrap from `main` | `make up`, gate0 |
| Snapshots on retained MinIO | Gate 0, PVC retention |
| Minor upgrade 9.5 → 9.6 | Version rationale, sources table |
| Scratch branch + **manual** sync | Branching section |
| PreSync / PostSync gates | Hook tables, sync waves |
| sslip.io ingress (port-forward fallback) | Local environment |
| Scenarios 1–5 | Failure table |
| No ES downgrade; snapshot restore | Scenario 4 |
| Evidence: gitignored runs vs `docs/samples` | Verification evidence |
| References | Sources consulted |

---

## Resolved decisions

| # | Decision |
|---|----------|
| 1 | **Minor upgrade 9.5.3 → 9.6.0** within major 9.x; versions tied to ECK support matrix and snapshot forward-restore rules (sources above) |
| 2 | **k3d only** (no kind) |
| 3 | **MinIO** in k3d, `repository-s3`, TLS to MinIO with trusted CA (HTTP optional fallback); **PVC retained** across ES recreation |
| 4 | **Thin Helm chart** `charts/eck-stack`; upgrade = one-line `version` bump |
| 5 | **Gitea in-cluster** now, public GitHub later via mirror: Argo creds via Make → K8s Secret; **go-public checklist** in README |
| 6 | **Argo PreSync** (preflight + fresh snapshot), **sync waves** ES→Kibana, **PostSync** verify; **manual sync only**; rollback config via `git revert` + sync; version rollback via snapshot into fresh old-version cluster |
| 7 | **Five scenarios**; **1–4 core**, **5** (Kibana) last |
| 8 | **3** ES nodes (all roles), **1** replica, **1** Kibana; ~12 GiB primary stack; budget extra restore cluster for scenario 4 |
| 9 | `docs/runs/` **gitignored**; redacted run in **`docs/samples/`** |
| 10 | **ingress-nginx + sslip.io** default (`../eck-ha-dr` pattern); port-forward fallback |
| 11 | **`argocd` / `mc`** via Make (`tools-argocd`, `tools-mc`) |

---

## Open questions

| Topic | Question |
|-------|----------|
| Scenario 4 footprint | **Minimal 1-node** vs **full 3-node** rollback Elasticsearch CR for the restore drill—trade RAM (~4 GiB vs ~6+ GiB) vs fidelity |
| 9.6.x patch pin | At W1, confirm latest **9.6.x** patch on [stack compatibility](https://www.elastic.co/docs/deploy-manage/deploy/cloud-on-k8s#stack-compatibility) / release notes and update `.env.example` if newer than **9.6.0** |

---

*Implementation status: planning only. Next step: Phase A workers W1, W2, W5, W9.*
## Upgrade commands
- `make upgrade`: Run minor upgrade (e.g. 9.5.3 -> 9.6.0) automatically through Argo CD sync and verification gates. Switches traffic to offpeak during sync.
- `make patch [PATCH_VERSION=9.5.4]`: Run patch upgrade by dynamically computing next patch or using provided version.
- `make upgrade-gated` / `make patch-gated`: Same as above but interactively prompts for confirmation before each critical step (including explaining the offpeak traffic switch).
- `make rollback-config`: Rollback a failed config change by reverting the scratch branch and re-syncing.
- `make rollback-restore`: Rollback a version/data failure via snapshot restore to a fresh cluster.
- `make upgrade-status`: Print URLs and current cluster version / sync status.
