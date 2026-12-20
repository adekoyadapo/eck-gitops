# Flow contract

Shared agreement between three pieces that are built separately:

| Piece | Lives in | Role |
|-------|----------|------|
| Make workflows | `scripts/` (GitOps path), `scripts/helm/` (Helm path) | Run the lifecycle and emit step events |
| Flow bridge | `tools/flow/` | Detects which flow is live, collects cluster state, serves it with the events |
| Flow UI | `ui/flow/` | Animated visualisation: live when a cluster exists, replay when none does |

Anything named here is fixed. Adding optional fields is fine; renaming or
removing needs agreement from all three sides first.

## 1. The two flows

Only one flow's cluster runs at a time: both bind host ports 80 and 443.

| | GitOps path (existing) | Helm path (new) |
|---|---|---|
| Flow name | `gitops` | `helm` |
| k3d cluster | `eck-gitops` | `eck-helm` |
| kube context | `k3d-eck-gitops` | `k3d-eck-helm` |
| Bring up / tear down | `make up` / `make teardown` | `make helm-up` / `make helm-teardown` |
| Desired state | Git branch → Argo CD → `charts/eck-stack` | `helm upgrade` with values in `helm/values/` |
| ECK operator | 3.5.0, static manifests | `elastic/eck-operator` chart, pinned latest (3.6.0) |
| Stack | local chart `charts/eck-stack` | `elastic/eck-stack` chart, pinned (0.21.0) |
| Elasticsearch | `es01` (3 mixed nodes), `es02` (2 nodes) | `es01` only: nodeSet `master` ×3, nodeSet `data` ×3 |
| Kibana | `kb01` | `kb01` |
| Generated state | `generated/` | `generated/helm/` |

A third flow, `kubectl` (plain `kubectl apply` of YAML), comes later. The UI
and bridge must treat the flow name as data, not as a two-way switch.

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

## 2. Step events

Scripts emit events with `scripts/lib/flow_events.sh` (usage is documented at
the top of that file). Each call appends one JSON line to
`generated/flow/events.jsonl`. Emitting never fails the calling script.

```ts
type FlowName = "gitops" | "helm" | "kubectl";

type Actor =
  | "engineer" | "make" | "git" | "gitea" | "argocd" | "helm" | "kubernetes"
  | "eck-operator" | "elasticsearch" | "kibana" | "minio" | "ingress" | "app";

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

Recommended step ids, so both flows read alike: `preflight`, `app-stop`,
`traffic`, `snapshot`, `git-push`, `argocd-sync`, `helm-upgrade`,
`operator-reconcile`, `roll-elasticsearch`, `roll-kibana`, `verify`,
`app-start`, `helm-rollback`, `restore`. The UI must not depend on this list.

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
  mode: "live" | "idle";          // idle: no flow cluster reachable
  flow: FlowName | null;          // the flow whose cluster is up
  detected: Record<FlowName, boolean>;
  cluster: { name: string; context: string; nodes: K8sNode[] } | null;
  operator: OperatorState | null;
  elasticsearch: ElasticsearchState[];
  kibana: KibanaState | null;
  ingress: IngressState | null;
  app: AppState | null;
  snapshots: SnapshotState | null;
  helm: HelmState | null;         // releases and history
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
  source: "recorded" | "illustrative";   // real run vs hand-authored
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

- Illustrative replays ship inside the UI bundle (`ui/flow/src/replays/`), so
  the UI works with no bridge at all.
- Recorded replays are written by the bridge to `tools/flow/replays/*.json`
  (committed) and listed by the API. `source` must say which is which, and the
  UI labels it.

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
| `FlowState.detected` | always has all three flow names; `kubectl` is `false` until that flow exists |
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
