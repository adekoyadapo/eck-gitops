// Tolerant readers for everything that crosses the wire. They never throw:
// unknown fields are dropped, wrong types fall back to safe defaults, and a
// section that cannot be read becomes null (or empty) with a note in errors.
import type {
  Actor,
  AppState,
  ArgoState,
  Condition,
  EceState,
  ElasticsearchState,
  EsNode,
  EventStatus,
  EventType,
  FlowEvent,
  FlowName,
  FlowState,
  GitState,
  Health,
  HelmState,
  KubectlState,
  IngressState,
  K8sEvent,
  KibanaState,
  NodeSetState,
  OperatorState,
  PlanStep,
  PodLifecycle,
  PodPhase,
  PodState,
  Replay,
  ReplayEvent,
  ReplayFrame,
  ReplayMeta,
  RunState,
  RunStatus,
  SnapshotState,
  StepNote,
  StepState,
  StepStatus,
} from '../contract.ts';

import { parseEce, redactCredentials } from './ece.ts';

type Obj = Record<string, unknown>;

export const KNOWN_FLOWS: readonly FlowName[] = ['gitops', 'helm', 'kubectl', 'ece'];
const ACTORS: readonly Actor[] = [
  'engineer', 'make', 'git', 'gitea', 'argocd', 'helm', 'kubectl', 'kubernetes',
  'eck-operator', 'ece-api', 'ece-allocator', 'elasticsearch', 'kibana', 'minio', 'ingress', 'app',
];
const EVENT_TYPES: readonly EventType[] = ['run.start', 'step.start', 'step.end', 'note', 'run.end'];
const EVENT_STATUSES: readonly EventStatus[] = ['running', 'ok', 'failed', 'skipped', 'rolled-back'];
const STEP_STATUSES: readonly StepStatus[] = ['pending', 'running', 'ok', 'failed', 'skipped', 'rolled-back'];
const RUN_STATUSES: readonly RunStatus[] = ['running', 'ok', 'failed', 'rolled-back'];
const LIFECYCLES: readonly PodLifecycle[] = [
  'running', 'terminating', 'pending', 'pulling', 'starting', 'image-error', 'crashloop', 'failed',
];
const PHASES: readonly PodPhase[] = ['Pending', 'Running', 'Succeeded', 'Failed', 'Unknown'];
const HEALTHS: readonly Health[] = ['green', 'yellow', 'red', 'unknown'];

export function isObj(v: unknown): v is Obj {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}
function str(v: unknown, d = ''): string {
  return typeof v === 'string' ? v : typeof v === 'number' ? String(v) : d;
}
function optStr(v: unknown): string | undefined {
  return typeof v === 'string' && v !== '' ? v : undefined;
}
function nullStr(v: unknown): string | null {
  return typeof v === 'string' && v !== '' ? v : null;
}
function num(v: unknown, d = 0): number {
  const n = typeof v === 'number' ? v : typeof v === 'string' ? Number(v) : NaN;
  return Number.isFinite(n) ? n : d;
}
function optNum(v: unknown): number | undefined {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v !== '' ? Number(v) : NaN;
  return Number.isFinite(n) ? n : undefined;
}
function bool(v: unknown, d = false): boolean {
  return typeof v === 'boolean' ? v : d;
}
function oneOf<T extends string>(v: unknown, allowed: readonly T[], d: T): T {
  return typeof v === 'string' && (allowed as readonly string[]).includes(v) ? (v as T) : d;
}
function optOneOf<T extends string>(v: unknown, allowed: readonly T[]): T | undefined {
  return typeof v === 'string' && (allowed as readonly string[]).includes(v) ? (v as T) : undefined;
}
function list<T>(v: unknown, fn: (x: unknown) => T | null): T[] {
  if (!Array.isArray(v)) return [];
  const out: T[] = [];
  for (const x of v) {
    try {
      const r = fn(x);
      if (r !== null) out.push(r);
    } catch {
      // drop the item, keep the rest
    }
  }
  return out;
}
function strList(v: unknown): string[] {
  return list(v, (x) => (typeof x === 'string' ? x : null));
}

export function parseActor(v: unknown): Actor | undefined {
  return optOneOf(v, ACTORS);
}

/** Actor names outside the contract list are kept as-is so new actors still render. */
export function parseActorLoose(v: unknown): Actor | undefined {
  if (typeof v !== 'string' || v === '') return undefined;
  return v as Actor;
}

export function parseFlowName(v: unknown): FlowName | null {
  return typeof v === 'string' && v !== '' ? (v as FlowName) : null;
}

export function parsePlanStep(v: unknown): PlanStep | null {
  if (!isObj(v)) return null;
  const id = str(v.id);
  if (!id) return null;
  const flowActor = parseActorLoose(v.actor);
  return {
    id,
    title: redactCredentials(str(v.title, id)),
    actor: flowActor ?? 'make',
    target: optStr(v.target),
    explain: optStr(v.explain) ? redactCredentials(str(v.explain)) : undefined,
    ...(optStr(v.expect) ? { expect: optStr(v.expect) } : {}),
  };
}

export function parseEvent(v: unknown): FlowEvent | null {
  if (!isObj(v)) return null;
  const type = optOneOf(v.type, EVENT_TYPES);
  if (!type) return null;
  const ev: FlowEvent = {
    v: 1,
    ts: str(v.ts),
    flow: (parseFlowName(v.flow) ?? 'unknown') as FlowEvent['flow'],
    run_id: str(v.run_id, 'unknown'),
    type,
  };
  const seq = optNum(v.seq);
  if (seq !== undefined) ev.seq = seq;
  const step = optStr(v.step);
  if (step) ev.step = step;
  const title = optStr(v.title);
  if (title) ev.title = title;
  const status = optOneOf(v.status, EVENT_STATUSES);
  if (status) ev.status = status;
  const actor = parseActorLoose(v.actor);
  if (actor) ev.actor = actor;
  const target = optStr(v.target);
  if (target) ev.target = target;
  const detail = optStr(v.detail);
  if (detail) ev.detail = redactCredentials(detail);
  const command = optStr(v.command);
  if (command) ev.command = redactCredentials(command);
  if (isObj(v.data)) ev.data = v.data;
  return ev;
}

export function parseReplayEvent(v: unknown): ReplayEvent | null {
  const ev = parseEvent(v);
  if (!ev || !isObj(v)) return null;
  return { ...ev, t: Math.max(0, num(v.t)) };
}

function parsePod(v: unknown): PodState | null {
  if (!isObj(v)) return null;
  const name = str(v.name);
  if (!name) return null;
  const pod: PodState = {
    name,
    phase: oneOf(v.phase, PHASES, 'Unknown'),
    ready: bool(v.ready),
    lifecycle: oneOf(v.lifecycle, LIFECYCLES, bool(v.ready) ? 'running' : 'pending'),
    image: str(v.image),
    version: nullStr(v.version),
    restarts: num(v.restarts),
    k8sNode: nullStr(v.k8sNode),
    startedAt: nullStr(v.startedAt),
  };
  const reason = optStr(v.reason);
  if (reason) pod.reason = reason;
  return pod;
}

function parseEsNode(v: unknown): EsNode | null {
  const pod = parsePod(v);
  if (!pod || !isObj(v)) return null;
  const node: EsNode = {
    ...pod,
    roles: strList(v.roles),
    joined: bool(v.joined),
    esVersion: nullStr(v.esVersion),
    isElectedMaster: bool(v.isElectedMaster),
  };
  const shards = optNum(v.shards);
  if (shards !== undefined) node.shards = shards;
  return node;
}

function parseNodeSet(v: unknown): NodeSetState | null {
  if (!isObj(v)) return null;
  const name = str(v.name);
  if (!name) return null;
  const nodes = list(v.nodes, parseEsNode);
  return {
    name,
    roles: strList(v.roles),
    desiredCount: num(v.desiredCount, nodes.length),
    statefulSet: str(v.statefulSet),
    nodes,
  };
}

function parseCondition(v: unknown): Condition | null {
  if (!isObj(v)) return null;
  const type = str(v.type);
  if (!type) return null;
  return {
    type,
    status: str(v.status),
    message: optStr(v.message),
    lastTransitionTime: optStr(v.lastTransitionTime),
  };
}

function parseElasticsearch(v: unknown): ElasticsearchState | null {
  if (!isObj(v)) return null;
  const name = str(v.name);
  if (!name) return null;
  const es: ElasticsearchState = {
    name,
    namespace: str(v.namespace),
    specVersion: str(v.specVersion),
    statusVersion: nullStr(v.statusVersion),
    phase: nullStr(v.phase),
    health: oneOf(v.health, HEALTHS, 'unknown'),
    availableNodes: num(v.availableNodes),
    conditions: list(v.conditions, parseCondition),
    upgradeInProgress: list(v.upgradeInProgress, (x) =>
      isObj(x) && str(x.name)
        ? { name: str(x.name), status: optStr(x.status), message: optStr(x.message), predicate: optStr(x.predicate) }
        : null,
    ),
    nodeSets: list(v.nodeSets, parseNodeSet),
  };
  if (isObj(v.cluster)) {
    const c = v.cluster;
    es.cluster = {
      numberOfNodes: num(c.numberOfNodes),
      activeShards: num(c.activeShards),
      relocatingShards: num(c.relocatingShards),
      initializingShards: num(c.initializingShards),
      unassignedShards: num(c.unassignedShards),
      activeShardsPercent: num(c.activeShardsPercent),
      shardAllocation: optStr(c.shardAllocation),
    };
  }
  const docs = optNum(v.docs);
  if (docs !== undefined) es.docs = docs;
  const gen = optNum(v.generation);
  if (gen !== undefined) es.generation = gen;
  const observed = optNum(v.observedGeneration);
  if (observed !== undefined) es.observedGeneration = observed;
  return es;
}

function parseKibana(v: unknown): KibanaState | null {
  if (!isObj(v)) return null;
  return {
    name: str(v.name, 'kibana'),
    namespace: str(v.namespace),
    specVersion: str(v.specVersion),
    statusVersion: nullStr(v.statusVersion),
    health: oneOf(v.health, HEALTHS, 'unknown'),
    pods: list(v.pods, parsePod),
  };
}

function parseOperator(v: unknown): OperatorState | null {
  if (!isObj(v)) return null;
  return {
    namespace: str(v.namespace),
    version: nullStr(v.version),
    ready: bool(v.ready),
    pod: parsePod(v.pod),
    installedBy: v.installedBy === 'helm' || v.installedBy === 'manifest' ? v.installedBy : null,
  };
}

function parseIngress(v: unknown): IngressState | null {
  if (!isObj(v)) return null;
  return {
    controllerReady: bool(v.controllerReady),
    className: nullStr(v.className),
    hosts: list(v.hosts, (x) =>
      isObj(x) && str(x.host) ? { host: redactCredentials(str(x.host)), service: str(x.service), url: redactCredentials(str(x.url)) } : null,
    ),
  };
}

function parseApp(v: unknown): AppState | null {
  if (!isObj(v)) return null;
  const app: AppState = {
    name: str(v.name, 'app'),
    namespace: str(v.namespace),
    desiredReplicas: num(v.desiredReplicas),
    readyReplicas: num(v.readyReplicas),
    trafficMode: v.trafficMode === 'peak' || v.trafficMode === 'offpeak' || v.trafficMode === 'pause' ? v.trafficMode : null,
  };
  if (isObj(v.stats)) app.stats = v.stats;
  return app;
}

function parseSnapshots(v: unknown): SnapshotState | null {
  if (!isObj(v)) return null;
  const l = v.latest;
  return {
    repository: nullStr(v.repository),
    count: num(v.count),
    latest: isObj(l) && str(l.name)
      ? {
          name: str(l.name),
          state: str(l.state, 'UNKNOWN'),
          startTime: str(l.startTime),
          endTime: nullStr(l.endTime),
          indices: num(l.indices),
        }
      : null,
  };
}

function parseKubectl(v: unknown): KubectlState | null {
  if (!isObj(v)) return null;
  return {
    dir: str(v.dir),
    current: typeof v.current === 'number' && Number.isFinite(v.current) ? v.current : null,
    applied: list<KubectlState['applied'][number]>(v.applied, (x) =>
      isObj(x) && typeof x.revision === 'number'
        ? {
            revision: num(x.revision),
            appliedAt: str(x.appliedAt),
            result: x.result === 'rejected' || x.result === 'removed' ? x.result : 'applied',
            healthy: bool(x.healthy),
            elasticsearch: str(x.elasticsearch),
            kibana: str(x.kibana),
            description: str(x.description),
          }
        : null,
    ).sort((a, b) => a.revision - b.revision),
  };
}

function parseHelm(v: unknown): HelmState | null {
  if (!isObj(v)) return null;
  return {
    releases: list(v.releases, (x) =>
      isObj(x) && str(x.name)
        ? {
            name: str(x.name),
            namespace: str(x.namespace),
            chart: str(x.chart),
            appVersion: str(x.appVersion),
            revision: num(x.revision),
            status: str(x.status),
            updated: str(x.updated),
          }
        : null,
    ),
    history: list(v.history, (x) =>
      isObj(x) && str(x.release)
        ? {
            release: str(x.release),
            revision: num(x.revision),
            status: str(x.status),
            chart: str(x.chart),
            description: str(x.description),
            updated: str(x.updated),
          }
        : null,
    ),
  };
}

function parseArgo(v: unknown): ArgoState | null {
  if (!isObj(v)) return null;
  return {
    app: str(v.app),
    syncStatus: str(v.syncStatus, 'Unknown'),
    healthStatus: str(v.healthStatus, 'Unknown'),
    targetRevision: str(v.targetRevision),
    revision: nullStr(v.revision),
    operationPhase: nullStr(v.operationPhase),
    operationMessage: nullStr(v.operationMessage),
    resources: list(v.resources, (x) =>
      isObj(x) && str(x.name)
        ? {
            kind: str(x.kind),
            name: str(x.name),
            status: str(x.status),
            health: nullStr(x.health),
            syncWave: nullStr(x.syncWave),
            hookPhase: nullStr(x.hookPhase),
          }
        : null,
    ),
  };
}

function parseGit(v: unknown): GitState | null {
  if (!isObj(v)) return null;
  return { targetRevision: str(v.targetRevision), scratchBranches: strList(v.scratchBranches) };
}

function parseK8sEvent(v: unknown): K8sEvent | null {
  if (!isObj(v)) return null;
  return {
    ts: str(v.ts),
    type: v.type === 'Warning' ? 'Warning' : 'Normal',
    reason: str(v.reason),
    object: str(v.object),
    message: str(v.message),
    source: str(v.source),
  };
}

function parseNote(n: unknown): StepNote | null {
  return isObj(n) && str(n.detail)
    ? { ts: str(n.ts), detail: str(n.detail), actor: parseActorLoose(n.actor), target: optStr(n.target) }
    : null;
}

function parseStep(v: unknown): StepState | null {
  if (!isObj(v)) return null;
  const id = str(v.id);
  if (!id) return null;
  return {
    id,
    title: str(v.title, id),
    actor: parseActorLoose(v.actor) ?? null,
    target: optStr(v.target),
    explain: optStr(v.explain),
    command: optStr(v.command),
    status: oneOf(v.status, STEP_STATUSES, 'pending'),
    startedAt: nullStr(v.startedAt),
    endedAt: nullStr(v.endedAt),
    detail: optStr(v.detail),
    notes: list(v.notes, parseNote),
    ...(optStr(v.expect) ? { expect: optStr(v.expect) } : {}),
  };
}

export function parseRun(v: unknown): RunState | null {
  if (!isObj(v)) return null;
  const id = str(v.id);
  if (!id) return null;
  return {
    id,
    flow: (parseFlowName(v.flow) ?? 'unknown') as RunState['flow'],
    kind: str(v.kind, 'run'),
    scenario: optStr(v.scenario),
    title: str(v.title, id),
    from: optStr(v.from),
    to: optStr(v.to),
    status: oneOf(v.status, RUN_STATUSES, 'running'),
    startedAt: str(v.startedAt),
    endedAt: nullStr(v.endedAt),
    currentStep: nullStr(v.currentStep),
    steps: list(v.steps, parseStep),
    ...(optStr(v.command) ? { command: optStr(v.command) } : {}),
    ...(Array.isArray(v.notes) ? { notes: list(v.notes, parseNote) } : {}),
  };
}

function section<T>(name: string, v: unknown, fn: (x: unknown) => T | null, errors: string[]): T | null {
  if (v === null || v === undefined) return null;
  try {
    const r = fn(v);
    if (r === null) errors.push(`UI could not read the ${name} section`);
    return r;
  } catch {
    errors.push(`UI could not read the ${name} section`);
    return null;
  }
}

export function emptyState(): FlowState {
  return {
    v: 1,
    generatedAt: '',
    mode: 'idle',
    flow: null,
    detected: { gitops: false, helm: false, kubectl: false },
    cluster: null,
    operator: null,
    elasticsearch: [],
    kibana: null,
    ingress: null,
    app: null,
    snapshots: null,
    helm: null,
    argocd: null,
    git: null,
    events: [],
    run: null,
    errors: [],
  };
}

export function parseFlowState(raw: unknown): FlowState {
  const s = emptyState();
  if (!isObj(raw)) {
    s.errors.push('UI received a state that is not an object');
    return s;
  }
  const errors = strList(raw.errors);
  s.generatedAt = str(raw.generatedAt);
  s.mode = raw.mode === 'live' ? 'live' : 'idle';
  s.flow = parseFlowName(raw.flow);
  if (isObj(raw.detected)) {
    const detected: Record<string, boolean> = { gitops: false, helm: false, kubectl: false };
    for (const [k, val] of Object.entries(raw.detected)) detected[k] = val === true;
    s.detected = detected as FlowState['detected'];
  }
  s.cluster = section('cluster', raw.cluster, (c) =>
    isObj(c)
      ? {
          name: str(c.name),
          context: str(c.context),
          nodes: list(c.nodes, (n) =>
            isObj(n) && str(n.name)
              ? { name: str(n.name), role: n.role === 'server' ? 'server' as const : 'agent' as const, ready: bool(n.ready) }
              : null,
          ),
        }
      : null,
  errors);
  s.operator = section('operator', raw.operator, parseOperator, errors);
  s.elasticsearch = list(raw.elasticsearch, parseElasticsearch);
  s.kibana = section('kibana', raw.kibana, parseKibana, errors);
  s.ingress = section('ingress', raw.ingress, parseIngress, errors);
  s.app = section('app', raw.app, parseApp, errors);
  s.snapshots = section('snapshots', raw.snapshots, parseSnapshots, errors);
  s.helm = section('helm', raw.helm, parseHelm, errors);
  // Optional: only the kubectl path sends it, and a state without it stays without it.
  if (raw.kubectl !== undefined) s.kubectl = section<KubectlState>('kubectl', raw.kubectl, parseKubectl, errors);
  // Optional: only the ECE path sends it, and ECK states without it stay without it.
  if (raw.ece !== undefined) s.ece = section<EceState>('ece', raw.ece, parseEce, errors);
  s.argocd = section('argocd', raw.argocd, parseArgo, errors);
  s.git = section('git', raw.git, parseGit, errors);
  s.events = list(raw.events, parseK8sEvent);
  s.run = section('run', raw.run, parseRun, errors);
  s.errors = errors.map(redactCredentials);
  return s;
}

export function parseReplayMeta(v: unknown): ReplayMeta | null {
  if (!isObj(v)) return null;
  const id = str(v.id);
  if (!id) return null;
  const source: ReplayMeta['source'] =
    v.source === 'recorded' ? 'recorded' : v.source === 'synthetic' ? 'synthetic' : 'illustrative';
  const origin = optStr(v.origin);
  return {
    id,
    title: redactCredentials(str(v.title, id)),
    flow: (parseFlowName(v.flow) ?? 'gitops') as FlowName,
    kind: str(v.kind, 'run'),
    scenario: optStr(v.scenario),
    from: optStr(v.from),
    to: optStr(v.to),
    source,
    ...(origin ? { origin: redactCredentials(origin) } : {}),
    recordedAt: str(v.recordedAt),
    durationMs: Math.max(0, num(v.durationMs)),
    outcome: v.outcome === 'failed' || v.outcome === 'rolled-back' ? v.outcome : 'ok',
    basedOn: optStr(v.basedOn),
    note: optStr(v.note) ? redactCredentials(str(v.note)) : undefined,
  };
}

/** Frames and events come back sorted by t; a replay with no frames is rejected. */
export function parseReplay(raw: unknown): Replay | null {
  if (!isObj(raw)) return null;
  const meta = parseReplayMeta(raw.meta);
  if (!meta) return null;
  const frames: ReplayFrame[] = list(raw.frames, (f) =>
    isObj(f) ? { t: Math.max(0, num(f.t)), state: parseFlowState(f.state) } : null,
  ).sort((a, b) => a.t - b.t);
  if (frames.length === 0) return null;
  const events = list(raw.events, parseReplayEvent).sort((a, b) => a.t - b.t);
  const lastT = Math.max(frames[frames.length - 1].t, events.length ? events[events.length - 1].t : 0);
  if (!meta.durationMs || meta.durationMs < lastT) meta.durationMs = lastT;
  return { v: 1, meta, frames, events };
}

export function parsePlan(v: unknown): PlanStep[] {
  return list(v, parsePlanStep);
}
