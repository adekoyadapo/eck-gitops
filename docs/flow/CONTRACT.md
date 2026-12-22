# Flow contract

Shared agreement between three pieces that are built separately:

| Piece | Lives in | Role |
|-------|----------|------|
| Make workflows | `scripts/` (GitOps path), `scripts/helm/` (Helm path), `scripts/kubectl/` (kubectl path), `scripts/ece/` (ECE path) | Run the lifecycle and emit step events (or submit ECE API plans) |
| Flow bridge | `tools/flow/` | Detects which flow is live, collects cluster or ECE API state, serves it with the events |
| Flow UI | `ui/flow/` | Animated visualisation: live when a cluster or ECE deployment exists, replay when none does |

Anything named here is fixed. Adding optional fields is fine; renaming or
removing needs agreement from all three sides first.

## 1. The four flows

Only one local k3d cluster runs at a time (all three bind host ports 80 and
443); the fourth flow (`ece`) talks over HTTPS to a remote Elastic Cloud
Enterprise API instead of a Kubernetes cluster.

| | GitOps path | Helm path | kubectl path | ECE path |
|---|---|---|---|---|
| Flow name | `gitops` | `helm` | `kubectl` | `ece` |
| k3d cluster | `eck-gitops` | `eck-helm` | `eck-kubectl` | none (ECE REST API) |
| kube context | `k3d-eck-gitops` | `k3d-eck-helm` | `k3d-eck-kubectl` | none |
| Bring up / tear down | `make up` / `make teardown` | `make helm-up` / `make helm-teardown` | `make kubectl-up` / `make kubectl-teardown` | `make ece-up` / `make ece-teardown FORCE=1` |
| Desired state | Git branch → Argo CD → `charts/eck-stack` | `helm upgrade` with values in `helm/values/` | `kubectl apply -f` of the manifests in `kubectl/manifests/` | `PUT /api/v1/deployments/{id}` plan payload |
| Control plane | ECK 3.5.0, static manifests | `elastic/eck-operator` chart, pinned latest (3.6.0) | 3.6.0, Elastic's `crds.yaml` and `operator.yaml` | Elastic Cloud Enterprise `/api/v1/deployments` |
| Stack | local chart `charts/eck-stack` | `elastic/eck-stack` chart, pinned (0.21.0) | plain manifests `kubectl/manifests/stack/` | ECE deployment `eck-flow-*` (1–3 availability zones) |
| Elasticsearch | `es01` (3 mixed nodes), `es02` (2 nodes) | `es01` only: nodeSet `master` ×3, nodeSet `data` ×3 | same as the Helm path | `main-elasticsearch` across 1–3 zones |
| Kibana | `kb01` | `kb01` | `kb01` | `main-kibana` (1–2 instances) |
| History of changes | Git commits | Helm revisions, in the cluster | applied manifests saved under `generated/kubectl/applied/` | ECE `plan_info.history` attempts |
| Generated state | `generated/` | `generated/helm/` | `generated/kubectl/` | `generated/ece/` |

The UI and bridge must treat the flow name as data, not as a fixed switch.

### Helm path names

| Thing | Value |
|-------|-------|
| Namespaces | `ingress-nginx`, `elastic-system`, `elastic-stack`, `minio`, `search-demo` |
| Helm releases | `ingress-nginx`, `elastic-operator`, `eck-stack`, `minio`, `search-demo` |
| Elasticsearch pods | `es01-es-master-{0,1,2}`, `es01-es-data-{0,1,2}` |
| Elasticsearch service / secret | `es01-es-http`, `es01-es-elastic-user` |
| Kibana service | `kb01-kb-http` |
| Hostnames | `es01`, `kb01`, `minio`, `s3`, `search` under `<HOST_IP_DASHED>.sslip.io` (same as the GitOps path) |
| Version catalog | `config/versions.yaml` via `scripts/version_catalog.py` (shared) |

Every Helm-path make target starts with `helm-`. Nothing on the Helm path uses
Argo CD, Gitea, or `kubectl apply` of manifests; snapshots, restores and
verification are API scripts behind make targets.

### kubectl path names

Namespaces, Elasticsearch and Kibana object names, services, hostnames and the
version catalog are the same as on the Helm path. There are no Helm releases.

| Thing | Value |
|-------|-------|
| Manifests | `kubectl/manifests/{minio,stack,search-demo}/`, with `${UPPER_CASE}` placeholders filled in by `scripts/kubectl/render.py` |
| Upstream manifests | ECK `crds.yaml` + `operator.yaml` and the ingress-nginx static manifest, pinned, downloaded once into `generated/kubectl/vendor/` |
| Operator webhook service | `elastic-webhook-server` (the Helm chart names it `elastic-operator-webhook`) |
| Applied-manifest history | `generated/kubectl/applied/<NNN>/` (the files of revision NNN) and `generated/kubectl/applied.tsv` |
| Revisions seen healthy | `generated/kubectl/good_revisions.tsv` |

Every kubectl-path make target starts with `kubectl-`. Nothing on the kubectl
path uses Argo CD, Gitea or Helm. Secrets are never written into manifest
files: they are created with `kubectl create secret … --dry-run=client -o yaml
| kubectl apply -f -`.

### ECE path names, actors, phases and steps

The ECE path (`flow: "ece"`) upgrades an Elasticsearch + Kibana deployment on
Elastic Cloud Enterprise via `GET /api/v1/deployments/{id}?show_plan_logs=true&show_plans=true&show_plan_history=true`.

| Thing | Value |
|-------|-------|
| Scope | Only deployments whose `name` starts with `eck-flow-*`; platform deployments (`logging-and-metrics`, `security-cluster`, `admin-console-elasticsearch`) and any other deployments are ignored |
| Resources | `main-elasticsearch` (`resources.elasticsearch[0]`) and `main-kibana` (`resources.kibana[0]`) across 1 to 3 availability zones |
| Trigger & actors | `engineer` → `ece-api` → `ece-allocator` → `elasticsearch` → `kibana`. **There is no `"make"` actor on the `ece` path**: the trigger is Engineer → ECE API/UI, even when driven locally via `make ece-*` |
| Phases (`EcePhase`) | `preflight` → `submit-plan` → `plan-steps` → `per-zone-rolling` → `verify` → `done` / `failed` |
| Hop kinds (`EceHopKind`) | `patch` (`8.19.5` → `8.19.23`), `minor` (`9.4.9` → `9.5.8`), `major` (`8.19.23` → `9.4.9`), or `null` when no version hop applies |
| Credentials | `ECE_URL`, `ECE_USER`, `ECE_PASSWORD` in `.env` (self-signed TLS, `verify=False`). Credentials, `elastic` passwords, API keys and auth headers never appear in `FlowState`, `Replay`, `errors`, or logs |
| Optional traffic | Read from `generated/ece/traffic.stats` and `generated/ece/traffic.mode` when present; omitted from `ece` when absent |

Friendly step labels (`ECE_STEP_TABLE` in `tools/flow/flow_contract.py`) map
observed ECE `plan_attempt_log[].step_id` values to human-readable titles,
actors and phases:

| Raw `step_id` | Friendly `label` | Actor | Phase |
|---|---|---|---|
| `plan-validator` | Validate deployment plan | `ece-api` | `submit-plan` |
| `log-initial-plan-data` | Record initial plan metadata | `ece-api` | `submit-plan` |
| `detect-plan-strategy` | Select upgrade strategy | `ece-api` | `submit-plan` |
| `calculate-incremental-elasticsearch-change` | Compute Elasticsearch topology diff | `ece-api` | `plan-steps` |
| `calculate-incremental-kibana-change` | Compute Kibana topology diff | `ece-api` | `plan-steps` |
| `resolve-instances-acls` | Resolve allocator network ACLs | `ece-api` | `plan-steps` |
| `validate-plan-safety` | Check cluster upgrade safety | `ece-api` | `plan-steps` |
| `validate-elasticsearch-plugin-versions` | Verify plugin compatibility | `ece-api` | `plan-steps` |
| `validate-plan-prerequisites` | Verify plan prerequisites | `ece-api` | `plan-steps` |
| `check-upgrade-rules` | Check version upgrade rules | `ece-api` | `plan-steps` |
| `check-enterprise-license` | Verify platform license | `ece-api` | `plan-steps` |
| `ensure-shield-system-key` | Ensure security system key | `ece-api` | `plan-steps` |
| `ensure-keystore-password` | Verify Elasticsearch keystore | `ece-api` | `plan-steps` |
| `ensure-app-auth-tokens` | Refresh service auth tokens | `ece-api` | `plan-steps` |
| `ensure-service-tokens` | Ensure Kibana service tokens | `ece-api` | `plan-steps` |
| `add-shield-user` | Sync internal platform user | `ece-api` | `plan-steps` |
| `create-es-users` | Configure Kibana system users | `ece-api` | `plan-steps` |
| `suspend-snapshotting` | Pause scheduled snapshots | `elasticsearch` | `plan-steps` |
| `wait-for-pending-snapshot` | Wait for in-flight snapshot | `elasticsearch` | `plan-steps` |
| `ensure-s3-resources` | Verify snapshot storage | `ece-api` | `plan-steps` |
| `get-snapshot-settings` | Load snapshot repository settings | `ece-api` | `plan-steps` |
| `checking-for-read-only-indices` | Check for read-only indices | `kibana` | `plan-steps` |
| `create-elasticsearch-instances` | Provision Elasticsearch containers | `ece-allocator` | `per-zone-rolling` |
| `create-kibana-instances` | Provision Kibana containers | `ece-allocator` | `per-zone-rolling` |
| `generate-node-certificates` | Issue node TLS certificates | `ece-allocator` | `per-zone-rolling` |
| `allocate-instances` | Allocate instances across zones | `ece-allocator` | `per-zone-rolling` |
| `override-instance-data` | Apply instance configuration | `ece-allocator` | `per-zone-rolling` |
| `update-initial-master-nodes` | Configure master election quorum | `elasticsearch` | `per-zone-rolling` |
| `seed-instances` | Seed cluster discovery hosts | `elasticsearch` | `per-zone-rolling` |
| `start-instances` | Start container instances | `ece-allocator` | `per-zone-rolling` |
| `wait-until-running` | Wait for instances to start | `elasticsearch` / `kibana` | `per-zone-rolling` |
| `rolling-upgrade` | Roll instances zone by zone (ES) / Roll Kibana instances (Kibana) | `elasticsearch` / `kibana` | `per-zone-rolling` |
| `resize-instances` | Resize allocator containers | `ece-allocator` | `per-zone-rolling` |
| `wait-until-masters-elected` | Wait for master election | `elasticsearch` | `verify` |
| `verify-non-split` | Verify cluster quorum | `elasticsearch` | `verify` |
| `wait-elasticsearch-version` | Wait for Elasticsearch target version | `kibana` | `verify` |
| `wait-until-elasticsearch-is-accessible` | Verify Kibana to Elasticsearch link | `kibana` | `verify` |
| `set-maintenance` | Clear maintenance mode | `ece-allocator` | `verify` |
| `apply-cluster-license` | Apply cluster license | `elasticsearch` | `verify` |
| `apply-monitoring-config` | Configure cluster monitoring | `elasticsearch` | `verify` |
| `apply-curation-settings` | Configure index curation | `elasticsearch` | `verify` |
| `apply-plan-settings` | Apply cluster plan settings | `elasticsearch` | `verify` |
| `configure-sso-role-mappings` | Configure Kibana role mappings | `kibana` | `verify` |
| `remove-unused-service-tokens` | Remove retired service tokens | `kibana` | `verify` |
| `post-plan-cleanup` | Run post-upgrade cleanup | `ece-api` | `verify` |
| `clean-up` | Retire replaced instances | `ece-allocator` | `verify` |
| `rollback-clean-up` | Clean up failed candidate instances | `ece-allocator` | `failed` |
| `plan-completed` | Finalize plan attempt | `ece-api` | `done` (or `failed` on error) |

**Fallback for unknown step IDs**: any `step_id` not in `ECE_STEP_TABLE` MUST
still be emitted and rendered. Its raw `id` is preserved verbatim, `known` is
`false`, and `label` falls back to a humanized form of the raw ID (splitting on
`-`/`_`/`.` and capitalising the first word, e.g. `"custom-precheck-v2"` →
`"Custom precheck v2"`). Unknown step IDs are never dropped or merged.

## 2. Step events

Scripts emit events with `scripts/lib/flow_events.sh` (usage is documented at
the top of that file). Each call appends one JSON line to
`generated/flow/events.jsonl`. Emitting never fails the calling script.

```ts
type FlowName = "gitops" | "helm" | "kubectl" | "ece";

type Actor =
  | "engineer" | "make" | "git" | "gitea" | "argocd" | "helm" | "kubectl" | "kubernetes"
  | "eck-operator" | "ece-api" | "ece-allocator" | "elasticsearch" | "kibana" | "minio" | "ingress" | "app";

interface PlanStep {
  id: string;        // stable within the run, kebab-case
  title: string;     // short, imperative: "Take pre-upgrade snapshot"
  actor: Actor;      // who performs it
  target?: string;   // component it acts on: "es01", "kb01", "search-demo"
  explain?: string;  // one or two sentences for the hover card
}

interface FlowEvent {
  v: 1;
  seq?: number;      // added by the bridge: 1-based line number in events.jsonl
  ts: string;        // ISO-8601 UTC
  flow: FlowName | "unknown";
  run_id: string;
  type: "run.start" | "step.start" | "step.end" | "note" | "run.end";
  step?: string;     // PlanStep.id
  title?: string;
  status?: "running" | "ok" | "failed" | "skipped" | "rolled-back";
  actor?: Actor;
  target?: string;
  detail?: string;   // human-readable result or explanation
  command?: string;  // the make target or command, for display
  data?: Record<string, unknown>;
}
```

`run.start` carries `data: { kind, scenario?, from?, to?, plan: PlanStep[] }`
where `kind` is one of `bootstrap`, `patch`, `upgrade`, `snapshot`, `rollback`,
`scenario`, `teardown`. The plan lists every step the run intends to perform,
in order, so the UI can draw the whole pipeline before anything happens. Steps
that turn out not to run end with `skipped`. A rollback that was not planned
shows up as extra steps after the failed one.

Recommended step ids, so the flows read alike: `preflight`, `app-stop`,
`traffic`, `snapshot`, `git-push`, `argocd-sync`, `helm-upgrade`,
`kubectl-apply`, `kubectl-apply-kibana`, `operator-reconcile`, `roll-elasticsearch`, `roll-kibana`,
`verify`, `app-start`, `helm-rollback`, `kubectl-rollback`, `restore`. The UI
must not depend on this list.

The events file is deleted by `make teardown` (`rm -rf generated`) and may be
truncated at any time. Readers must cope with it disappearing or shrinking.

## 3. Live state

The bridge serves on `http://127.0.0.1:8098` (`FLOW_PORT`).

| Endpoint | Returns |
|----------|---------|
| `GET /api/flow/health` | `{ ok: true }` |
| `GET /api/flow/state` | `FlowState` |
| `GET /api/flow/events?after=<seq>` | `{ events: FlowEvent[] }` |
| `GET /api/flow/stream` | Server-Sent Events: `state` (a `FlowState`, on change and at least every 5 s), `flow` (one `FlowEvent`), `ping` |
| `GET /api/flow/replays` | `{ replays: ReplayMeta[] }` |
| `GET /api/flow/replays/<id>` | `Replay` |
| `GET /` and other paths | the built UI from `ui/flow/dist` |

```ts
interface FlowState {
  v: 1;
  generatedAt: string;
  mode: "live" | "idle";          // idle: no flow cluster or active ECE deployment reachable
  flow: FlowName | null;          // the flow that is live
  detected: Record<FlowName, boolean>;
  cluster: { name: string; context: string; nodes: K8sNode[] } | null; // null on the ece path
  operator: OperatorState | null;
  elasticsearch: ElasticsearchState[];
  kibana: KibanaState | null;
  ingress: IngressState | null;
  app: AppState | null;
  snapshots: SnapshotState | null;
  helm: HelmState | null;         // releases and history; null on the kubectl and ece paths
  kubectl?: KubectlState | null;  // kubectl only: the applied-manifest history
  ece?: EceState | null;          // ece only (or degraded ECE state): deployment, zones, plan steps
  argocd: ArgoState | null;       // gitops only
  git: GitState | null;           // gitops only
  events: K8sEvent[];             // most recent 50, newest last
  run: RunState | null;           // open run, else the last finished one
  errors: string[];               // collector problems, safe to display
}

interface K8sNode { name: string; role: "server" | "agent"; ready: boolean }

interface PodState {
  name: string;
  phase: "Pending" | "Running" | "Succeeded" | "Failed" | "Unknown";
  ready: boolean;
  lifecycle:
    | "running" | "terminating" | "pending" | "pulling" | "starting"
    | "image-error" | "crashloop" | "failed";
  image: string;                  // main container image
  version: string | null;         // stack version parsed from the image tag
  restarts: number;
  k8sNode: string | null;
  startedAt: string | null;
  reason?: string;                // e.g. "ImagePullBackOff"
}

interface EsNode extends PodState {
  roles: string[];                // ["master"], ["data", "ingest"], ...
  joined: boolean;                // listed by Elasticsearch as a cluster member
  esVersion: string | null;       // version Elasticsearch reports for it
  isElectedMaster: boolean;
  shards?: number;
}

interface NodeSetState {
  name: string;
  roles: string[];
  desiredCount: number;
  statefulSet: string;
  nodes: EsNode[];
}

interface ElasticsearchState {
  name: string;
  namespace: string;
  specVersion: string;            // desired: CR .spec.version
  statusVersion: string | null;   // CR .status.version
  phase: string | null;           // Ready | ApplyingChanges | MigratingData | Stalled | Invalid
  health: "green" | "yellow" | "red" | "unknown";
  availableNodes: number;
  conditions: { type: string; status: string; message?: string; lastTransitionTime?: string }[];
  // CR .status.inProgressOperations.upgrade.nodes: what the operator is waiting on
  upgradeInProgress: { name: string; status?: string; message?: string; predicate?: string }[];
  nodeSets: NodeSetState[];
  cluster?: {
    numberOfNodes: number;
    activeShards: number;
    relocatingShards: number;
    initializingShards: number;
    unassignedShards: number;
    activeShardsPercent: number;
    shardAllocation?: string;     // cluster.routing.allocation.enable
  };
  docs?: number;
}

interface KibanaState {
  name: string;
  namespace: string;
  specVersion: string;
  statusVersion: string | null;
  health: "green" | "yellow" | "red" | "unknown";
  pods: PodState[];
}

interface OperatorState {
  namespace: string;
  version: string | null;
  ready: boolean;
  pod: PodState | null;
  installedBy: "helm" | "manifest" | null;
}

interface IngressState {
  controllerReady: boolean;
  className: string | null;
  hosts: { host: string; service: string; url: string }[];
}

interface AppState {
  name: string;
  namespace: string;
  desiredReplicas: number;
  readyReplicas: number;
  trafficMode: "peak" | "offpeak" | "pause" | null;
  stats?: Record<string, unknown>;  // the app's /stats JSON
}

interface SnapshotState {
  repository: string | null;
  count: number;
  latest: { name: string; state: string; startTime: string; endTime: string | null; indices: number } | null;
}

interface HelmState {
  releases: { name: string; namespace: string; chart: string; appVersion: string; revision: number; status: string; updated: string }[];
  history: { release: string; revision: number; status: string; chart: string; description: string; updated: string }[];
}

// The kubectl path's stand-in for Helm history: every set of stack manifests
// that was applied, read from generated/kubectl/applied.tsv.
interface KubectlState {
  dir: string;                    // "generated/kubectl/applied"
  current: number | null;         // revision the cluster holds now
  applied: {
    revision: number;
    appliedAt: string;
    result: "applied" | "rejected" | "removed";
    healthy: boolean;             // seen healthy: a revision `make kubectl-rollback` may return to
    elasticsearch: string;        // "8.19.26", or "8.19.26 (image :does-not-exist)"
    kibana: string;               // version, "left out", or version with a note
    description: string;
  }[];                            // oldest first, at most the 30 newest
}

type EceActor = "engineer" | "ece-api" | "ece-allocator" | "elasticsearch" | "kibana";

type EcePhase =
  | "preflight"
  | "submit-plan"
  | "plan-steps"
  | "per-zone-rolling"
  | "verify"
  | "done"
  | "failed";

type EceHopKind = "patch" | "minor" | "major";

interface EceInstance {
  name: string;                   // e.g. "instance-0000000000"
  resource: "elasticsearch" | "kibana";
  zone: string;                   // availability zone, e.g. "zone-1"
  allocatorId: string | null;     // allocator host id, e.g. "10.0.1.4"
  version: string | null;         // service_version, e.g. "8.19.23"
  running: boolean;               // service_running
  healthy: boolean;               // healthy
  containerStarted: boolean;
  maintenanceMode: boolean;
  roles: string[];                // node_roles on ES, ["kibana"] on Kibana
  memoryMb: number | null;        // memory.instance_capacity
  isMaster?: boolean;             // true when ES master_info names this instance
}

interface EceZoneState {
  zone: string;                   // "zone-1", "zone-2", "zone-3"
  allocatorIds: string[];         // allocators hosting instances in this zone
  healthy: boolean;               // every instance in this zone is running and healthy
  instances: EceInstance[];
}

interface EceResourceSummary {
  refId: string;                  // "main-elasticsearch" | "main-kibana"
  status: string | null;          // "started" | "initializing" | "stopped" | "stopping"
  healthy: boolean;
  currentVersion: string | null;
  targetVersion: string | null;
  zoneCount: number;
  instances: EceInstance[];
  masterInstance?: string | null; // Elasticsearch elected master instance name
  endpoint?: string | null;       // public hostname (never includes credentials)
}

interface EcePlanStep {
  id: string;                     // raw ECE step_id (never dropped, even when unknown)
  label: string;                  // friendly label from ECE_STEP_TABLE, or humanized fallback
  known: boolean;                 // true if id is in ECE_STEP_TABLE, false for unknown ids
  resource: "elasticsearch" | "kibana";
  actor: EceActor;
  phase: EcePhase;
  status: "pending" | "running" | "ok" | "failed";
  stage: string | null;           // raw ECE stage ("starting" | "in_progress" | "completed" | null)
  startedAt: string | null;       // ISO-8601 UTC
  endedAt: string | null;         // ISO-8601 UTC
  durationMs: number | null;
  detail?: string;                // latest scrubbed info_log message
}

interface EceFailedAttempt {
  attemptId: string | null;
  targetVersion: string | null;
  failedStepId: string | null;
  failedStepLabel: string | null;
  error: string;                  // scrubbed failure message
  startedAt: string | null;
  endedAt: string | null;
  rolledBack: boolean;            // true when candidate instances were cleaned up or pending plan cancelled
  stayedOnPreviousVersion: boolean; // true when live instances remained running on previousVersion
  previousVersion: string | null;
}

interface EceAttemptSummary {
  attemptId: string;
  version: string | null;
  status: "succeeded" | "failed" | "rolled-back";
  healthy: boolean;
  startedAt: string | null;
  endedAt: string | null;
  durationMs: number | null;
  error?: string;
}

interface EceTraffic {
  mode: "peak" | "offpeak" | "stop" | null;
  readsOk: number;
  readsErr: number;
  writesOk: number;
  writesErr: number;
  failedWindows: number;
  failedWindow: {
    firstAt: string;              // ISO-8601 UTC
    lastAt: string;               // ISO-8601 UTC
    seconds: number;
  } | null;
}

interface EceState {
  deploymentId: string | null;
  deploymentName: string | null;  // always matches "eck-flow-*" when non-null
  region: string | null;
  status: string | null;
  healthy: boolean;
  degraded: boolean;              // true when polling the ECE API failed
  error: string | null;           // short credential-free API error when degraded
  currentVersion: string | null;  // live running Elasticsearch version
  targetVersion: string | null;   // pending or failed target Elasticsearch version
  previousVersion: string | null; // prior healthy version from plan history
  kibanaVersion: string | null;
  kibanaTargetVersion: string | null;
  hopKind: EceHopKind | null;     // "patch" | "minor" | "major" | null
  phase: EcePhase;
  planAttemptId: string | null;
  planStatus: "idle" | "running" | "succeeded" | "failed" | "rolled-back";
  stayedOnPreviousVersion: boolean;
  failedAttempt: EceFailedAttempt | null;
  startedAt: string | null;       // ISO-8601 UTC
  endedAt: string | null;         // ISO-8601 UTC
  elapsedSeconds: number | null;
  zoneCount: number;              // 1..3 (0 when degraded with no deployment)
  zones: EceZoneState[];
  elasticsearch: EceResourceSummary | null;
  kibana: EceResourceSummary | null;
  steps: EcePlanStep[];
  history: EceAttemptSummary[];
  traffic?: EceTraffic;           // present only when generated/ece/traffic.{stats,mode} exists
  source?: string;                // "live ECE" when polled from ECE_URL, "synthetic (fake ECE)" when generated from FakeEce
}

interface ArgoState {
  app: string;
  syncStatus: string;
  healthStatus: string;
  targetRevision: string;
  revision: string | null;
  operationPhase: string | null;
  operationMessage: string | null;
  resources: { kind: string; name: string; status: string; health: string | null; syncWave: string | null; hookPhase: string | null }[];
}

interface GitState { targetRevision: string; scratchBranches: string[] }

interface K8sEvent { ts: string; type: "Normal" | "Warning"; reason: string; object: string; message: string; source: string }

interface RunState {
  id: string;
  flow: FlowName | "unknown";
  kind: string;
  scenario?: string;
  title: string;
  from?: string;
  to?: string;
  status: "running" | "ok" | "failed" | "rolled-back";
  startedAt: string;
  endedAt: string | null;
  currentStep: string | null;
  steps: StepState[];             // plan order, then unplanned steps in arrival order
}

interface StepState {
  id: string;
  title: string;
  actor: Actor | null;
  target?: string;
  explain?: string;
  command?: string;
  status: "pending" | "running" | "ok" | "failed" | "skipped" | "rolled-back";
  startedAt: string | null;
  endedAt: string | null;
  detail?: string;
  notes: { ts: string; detail: string; actor?: Actor; target?: string }[];
}
```

Every collector has a timeout and fails soft: a section that cannot be read is
`null` (or empty) and a line is added to `errors`. `GET /api/flow/state` always
answers quickly, from cache if needed.

## 4. Replays

A replay is a recorded run: the frames of `FlowState` the bridge saw, plus the
events, with `t` in milliseconds from the start.

```ts
interface ReplayMeta {
  id: string;
  title: string;
  flow: FlowName;
  kind: string;
  scenario?: string;
  from?: string;
  to?: string;
  source: "recorded" | "synthetic" | "illustrative"; // live capture vs fake-generated vs hand-authored
  origin?: string;                // provenance label: e.g. "live ECE (2026-12-21)" or "synthetic (fake ECE)"
  note?: string;                  // caveat or provenance detail for hover/banner display
  basedOn?: string;               // source run_id when step events derive from an event log
  recordedAt: string;
  durationMs: number;
  outcome: "ok" | "failed" | "rolled-back";
}

interface Replay {
  v: 1;
  meta: ReplayMeta;
  frames: { t: number; state: FlowState }[];
  events: (FlowEvent & { t: number })[];
}
```

- Illustrative replays (`source: "illustrative"`) ship inside the UI bundle
  (`ui/flow/src/replays/`), so the UI works with no bridge at all.
- Synthetic replays (`source: "synthetic"`, `origin: "synthetic (fake ECE)"`,
  file names `synthetic-*`) are generated from test doubles (`FakeEce`) under
  `tools/flow/replays/`. The UI MUST label `source: "synthetic"` as a
  **Synthetic replay** (never "Recorded run").
- Recorded replays (`source: "recorded"`) are captured by the bridge from a
  live cluster or live ECE API into `tools/flow/replays/*.json` (committed) and
  listed by `/api/flow/replays`. On the `ece` path, real recordings carry
  `origin: "live ECE (YYYY-MM-DD)"` with the capture date, and the UI labels
  them as a **Recorded run**.

## 5. What the UI does on load

1. Ask the bridge for state. If it answers with `mode: "live"`, show that flow
   live and follow the stream.
2. If the bridge is unreachable or `mode: "idle"`, switch to replay and offer
   the available replays.
3. Show clearly, at all times, whether the view is live or a replay, and which
   flow it is. Let the viewer switch by hand.

## 6. Who edits what

| Area | Owner |
|------|-------|
| `helm/`, `scripts/helm/`, `mk/helm.mk`, `docs/helm/`, Helm section of `.env.example` | Helm path |
| `kubectl/`, `scripts/kubectl/`, `mk/kubectl.mk`, `docs/kubectl/`, kubectl section of `.env.example` | kubectl path |
| `tools/flow/`, `mk/flow.mk`, `scripts/lib/flow_events.sh`, event calls added to existing `scripts/*.sh`, `docs/flow/` | Flow bridge |
| `ui/flow/` | Flow UI |
| `Makefile`, `README.md`, `.gitignore`, this file | Coordinator |

The root `Makefile` includes `mk/*.mk`; add targets there, not in `Makefile`.

## 7. Optional additions by the flow bridge

Everything above is unchanged. The bridge adds the following; all of it is
optional for readers, and a UI that ignores it still works. Details are in
[README.md](README.md).

Fields:

| Where | Addition |
|-------|----------|
| `ElasticsearchState` | `generation?: number`, `observedGeneration?: number` (CR `.metadata.generation` and `.status.observedGeneration`; they differ while the operator has not yet seen a change) |
| `RunState` | `command?: string` (from `run.start`), `notes?: { ts, detail, actor?, target? }[]` (notes that name no step) |
| `AppState.stats` | the app's `/stats` JSON with `per_minute` cut to the last 15 buckets and without `latencies_ms` |
| `FlowState.detected` | has all four flow names (`gitops`, `helm`, `kubectl`, `ece`); older replays with fewer keys remain valid |
| `FlowState.kubectl` | on the kubectl path, the applied-manifest history (`KubectlState`); absent or `null` on the other paths. `FlowState.helm` is `null` on the kubectl path: there are no releases |
| `FlowState.ece` | on the `ece` path (or when ECE polling fails in degraded mode), the live ECE deployment state (`EceState`); absent on the Kubernetes paths. `FlowState.cluster` and `FlowState.helm` are `null` on the `ece` path |
| `FlowState.run` | also filled in while `mode` is `idle` (a bootstrap run starts before its cluster exists) |
| Frames in a recorded `Replay` | `state.events` holds the newest 20, not 50 |

Endpoints:

| Endpoint | Addition |
|----------|----------|
| `GET /api/flow/health` | also `service: "flow-bridge"` and `pid` |
| `GET /api/flow/events` | response also has `generation` (goes up when the events file is replaced or truncated; `seq` restarts at 1) and `lastSeq`; request accepts `gen=<generation>` |
| `GET /api/flow/stream` | `flow` events carry `id: <seq>`; `?after=<seq>` or `Last-Event-ID` replays later events first; `ping` data is `{ ts }` |
| `GET /api/flow/record` | `{ recording: false }` or `{ recording: true, startedAt, elapsedMs, frames, events, runId, autoStop }` |
| `POST /api/flow/record/start` | body `{ title?, id?, auto? }`; 202 with the status, 409 when already recording |
| `POST /api/flow/record/stop` | 200 with `{ saved: true, replay: ReplayMeta, path, frames, events, bytes }` or `{ saved: false, reason }`, 409 when not recording |
| all `/api/flow/*` | CORS for `http://localhost:*`, `http://127.0.0.1:*` and `http://[::1]:*` origins, so the Vite dev server can call the bridge; any other `Host` or `Origin` gets 403 |

Behaviour the contract left open:

- When a run ends, plan steps that never started are reported as `skipped`,
  whether or not the script said so.
- A step that was not in the plan is placed after the last step that has
  started, not at the end of the list.
- `step.start` events from the GitOps scripts carry no `title`; the plan
  supplies it.
- A script stopped by a signal (Ctrl-C, `kill`, a closed terminal) ends its
  run as `failed`. The step in progress gets `step.end` with `failed`, and
  that event and `run.end` carry a `detail` that starts with `interrupted`.
- The events file disappearing or shrinking (section 2) while a run is open:
  lines written before it went are still read. A run that is still open then
  stays `running` for 30 seconds or until another run starts, whichever is
  first, and is then reported as `failed`, with its running step `failed`,
  its pending steps `skipped`, and a line in `RunState.notes` saying that the
  outcome is unknown. Events with the same `run_id` in the new file continue
  the run.
- `FlowState.run` is the latest run that is still open, except when another
  run started after it and has ended since the open run last reported; then
  it is that finished run. A run that never reports its end therefore cannot
  hide later runs.
- The bridge keeps the 20 most recent runs, at most 500 steps per run and 200
  notes per step and per run.

`scripts/lib/flow_events.sh` gained helpers on top of the original functions,
which are unchanged: `flow_plan_step`, `flow_plan`, `flow_run_open`,
`flow_run_close`, `flow_run_result`, `flow_run_guard`, `flow_done`,
`flow_skip_pending`, `flow_shared_begin`, `flow_stage`, and the GitOps plan
builders `flow_gitops_plan_*`. A script that calls `flow_run_guard` must end
with `flow_done`; without it the guard cannot tell a finished script from an
interrupted one and reports the run as `failed`. `flow_run_end` removes
`generated/flow/current_run` only when the marker names the run that is
ending (it used to remove it always). Environment they use: `FLOW_RUN_SHARED`,
`FLOW_RUN_ACTIVE`, `FLOW_IN_STAGE`, `FLOW_WATCH_INTERVAL`. The Helm path may
use the helpers or ignore them.

What a real ECK 3.6.0 cluster showed that is worth knowing when reading
`FlowState`:

- `.status.inProgressOperations.upgrade` has only `lastUpdatedTime` when no
  upgrade is running; `nodes` is absent, so `upgradeInProgress` is `[]`.
- `conditions` includes `ResourcesAwareManagement` with status `False` and a
  long message on a healthy cluster. It is not a sign of trouble.
- `helm` is not `null` on the GitOps path either: Gitea is a Helm release.
