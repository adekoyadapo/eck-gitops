// Builder for illustrative replays. A scenario mutates one FlowState over
// virtual time; every wait() records a frame, and step events go through the
// same reducer the UI uses, so FlowState.run in each frame matches the events.
import type {
  Actor,
  ElasticsearchState,
  EsNode,
  EventStatus,
  FlowEvent,
  FlowName,
  FlowState,
  K8sEvent,
  KibanaState,
  PlanStep,
  PodState,
  Replay,
  ReplayEvent,
  ReplayFrame,
  ReplayMeta,
} from '../../src/contract.ts';
import { reduceRun } from '../../src/lib/run.ts';

export const ES_IMAGE = 'docker.elastic.co/elasticsearch/elasticsearch';
export const KB_IMAGE = 'docker.elastic.co/kibana/kibana';
const K8S_EVENT_LIMIT = 14;

export function compareVersions(a: string, b: string): number {
  const pa = a.split(/[.-]/).map((x) => Number.parseInt(x, 10) || 0);
  const pb = b.split(/[.-]/).map((x) => Number.parseInt(x, 10) || 0);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const d = (pa[i] ?? 0) - (pb[i] ?? 0);
    if (d !== 0) return d;
  }
  return 0;
}

/** Small deterministic PRNG so regenerating replays gives identical files. */
export function rng(seed: number): () => number {
  let s = seed >>> 0;
  return () => {
    s = (s + 0x6d2b79f5) >>> 0;
    let t = s;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export interface SimOptions {
  id: string;
  title: string;
  flow: FlowName;
  kind: string;
  scenario?: string;
  from?: string;
  to?: string;
  recordedAt: string;
  runId: string;
  initial: FlowState;
  seed?: number;
}

type EventExtra = Partial<Pick<FlowEvent, 'actor' | 'target' | 'detail' | 'command' | 'data' | 'title'>>;

export class Sim {
  t = 0;
  readonly opts: SimOptions;
  readonly base: number;
  readonly state: FlowState;
  readonly frames: ReplayFrame[] = [];
  readonly events: ReplayEvent[] = [];
  readonly rand: () => number;
  private lastFrameT = -1;

  constructor(opts: SimOptions) {
    this.opts = opts;
    this.base = Date.parse(opts.recordedAt);
    this.state = structuredClone(opts.initial);
    this.rand = rng(opts.seed ?? 7);
  }

  iso(t = this.t): string {
    return new Date(this.base + t).toISOString().replace(/\.\d{3}Z$/, 'Z');
  }

  /** Records a frame for the current moment, then advances the clock. */
  wait(seconds: number): void {
    this.frame();
    this.t += Math.round(seconds * 1000);
  }

  frame(): void {
    if (this.lastFrameT === this.t && this.frames.length) {
      this.frames[this.frames.length - 1] = { t: this.t, state: this.snapshot() };
      return;
    }
    this.frames.push({ t: this.t, state: this.snapshot() });
    this.lastFrameT = this.t;
  }

  private snapshot(): FlowState {
    const s = structuredClone(this.state);
    s.generatedAt = this.iso();
    return s;
  }

  private emit(e: Omit<FlowEvent, 'v' | 'ts' | 'flow' | 'run_id'>): void {
    const ev: ReplayEvent = { v: 1, ts: this.iso(), flow: this.opts.flow, run_id: this.opts.runId, ...e, t: this.t };
    this.events.push(ev);
    this.state.run = reduceRun(this.events);
  }

  runStart(plan: PlanStep[]): void {
    const { kind, scenario, from, to } = this.opts;
    const data: Record<string, unknown> = { kind };
    if (scenario) data.scenario = scenario;
    if (from) data.from = from;
    if (to) data.to = to;
    data.plan = plan;
    this.emit({ type: 'run.start', title: this.opts.title, status: 'running', actor: 'engineer', data });
  }

  stepStart(step: string, extra: EventExtra = {}): void {
    const planned = this.plannedStep(step);
    this.emit({
      type: 'step.start',
      step,
      status: 'running',
      title: extra.title ?? planned?.title,
      actor: extra.actor ?? planned?.actor,
      target: extra.target ?? planned?.target,
      ...(extra.command ? { command: extra.command } : {}),
      ...(extra.detail ? { detail: extra.detail } : {}),
      ...(extra.data ? { data: extra.data } : {}),
    });
  }

  stepEnd(step: string, status: Exclude<EventStatus, 'running'>, extra: EventExtra = {}): void {
    this.emit({ type: 'step.end', step, status, ...extra });
  }

  note(step: string, detail: string, actor: Actor, target?: string): void {
    this.emit({ type: 'note', step, detail, actor, ...(target ? { target } : {}) });
  }

  runEnd(status: 'ok' | 'failed' | 'rolled-back', detail?: string): void {
    this.emit({ type: 'run.end', status, ...(detail ? { detail } : {}) });
  }

  private plannedStep(id: string): PlanStep | undefined {
    const start = this.events.find((e) => e.type === 'run.start');
    const plan = (start?.data?.plan ?? []) as PlanStep[];
    return plan.find((p) => p.id === id);
  }

  k8s(type: K8sEvent['type'], reason: string, object: string, message: string, source: string): void {
    this.state.events.push({ ts: this.iso(), type, reason, object, message, source });
    if (this.state.events.length > K8S_EVENT_LIMIT) this.state.events.splice(0, this.state.events.length - K8S_EVENT_LIMIT);
  }

  es(name: string): ElasticsearchState {
    const es = this.state.elasticsearch.find((e) => e.name === name);
    if (!es) throw new Error(`no cluster ${name}`);
    return es;
  }

  kibana(): KibanaState {
    if (!this.state.kibana) throw new Error('no kibana');
    return this.state.kibana;
  }

  node(esName: string, pod: string): EsNode | undefined {
    for (const set of this.es(esName).nodeSets) {
      const n = set.nodes.find((x) => x.name === pod);
      if (n) return n;
    }
    return undefined;
  }

  /** Recomputes the fields Elasticsearch and ECK derive from the nodes. */
  refreshCluster(esName: string): void {
    const es = this.es(esName);
    const nodes = es.nodeSets.flatMap((s) => s.nodes);
    const joined = nodes.filter((n) => n.joined);
    es.availableNodes = nodes.filter((n) => n.ready).length;
    const versions = nodes.map((n) => n.version).filter((v): v is string => !!v);
    if (versions.length) es.statusVersion = versions.sort(compareVersions)[0];
    if (es.cluster) es.cluster.numberOfNodes = joined.length;
  }

  setUpgradeQueue(esName: string, entries: { name: string; status?: string; message?: string; predicate?: string }[]): void {
    this.es(esName).upgradeInProgress = entries;
  }

  /** Advances app traffic counters for `seconds` of the given mode. */
  traffic(seconds: number, failRate = 0): void {
    const app = this.state.app;
    if (!app || !app.stats) return;
    const perSec = app.desiredReplicas === 0 || app.readyReplicas === 0 ? 0 : app.trafficMode === 'peak' ? 90 : app.trafficMode === 'offpeak' ? 9 : 0;
    const totals = app.stats.totals as Record<string, number>;
    const ops = Math.round(perSec * seconds);
    const failed = Math.round(ops * failRate);
    totals.ok += ops - failed;
    totals.failed = (totals.failed ?? 0) + failed;
    const lat = app.stats.latency_ms as Record<string, number>;
    lat.p95 = Math.round((8 + this.rand() * 4 + failRate * 400) * 10) / 10;
    app.stats.mode = app.trafficMode;
    const writesPerSec = app.trafficMode === 'peak' ? 30 : app.trafficMode === 'offpeak' ? 3 : 0;
    for (const es of this.state.elasticsearch) {
      if (es.name === 'es01' && es.docs !== undefined && perSec > 0) es.docs += Math.round(writesPerSec * seconds);
    }
  }
}

export function finish(sim: Sim): Replay {
  sim.frame();
  const last = sim.events[sim.events.length - 1];
  const outcome = last?.type === 'run.end' && (last.status === 'failed' || last.status === 'rolled-back') ? last.status : 'ok';
  const meta: ReplayMeta = {
    id: sim.opts.id,
    title: sim.opts.title,
    flow: sim.opts.flow,
    kind: sim.opts.kind,
    ...(sim.opts.scenario ? { scenario: sim.opts.scenario } : {}),
    ...(sim.opts.from ? { from: sim.opts.from } : {}),
    ...(sim.opts.to ? { to: sim.opts.to } : {}),
    source: 'illustrative',
    recordedAt: sim.opts.recordedAt,
    durationMs: sim.t,
    outcome,
  };
  return { v: 1, meta, frames: sim.frames, events: sim.events };
}

// ---------------------------------------------------------------------------
// Pod helpers

export function esPod(name: string, version: string, roles: string[], k8sNode: string, startedAt: string, shards: number): EsNode {
  return {
    name,
    phase: 'Running',
    ready: true,
    lifecycle: 'running',
    image: `${ES_IMAGE}:${version}`,
    version,
    restarts: 0,
    k8sNode,
    startedAt,
    roles,
    joined: true,
    esVersion: version,
    isElectedMaster: false,
    shards,
  };
}

export function kbPod(name: string, version: string, k8sNode: string, startedAt: string): PodState {
  return {
    name,
    phase: 'Running',
    ready: true,
    lifecycle: 'running',
    image: `${KB_IMAGE}:${version}`,
    version,
    restarts: 0,
    k8sNode,
    startedAt,
  };
}

function setFor(es: ElasticsearchState, pod: string) {
  const set = es.nodeSets.find((s) => s.nodes.some((n) => n.name === pod) || pod.startsWith(`${s.statefulSet}-`));
  if (!set) throw new Error(`no nodeSet for ${pod}`);
  return set;
}

export interface RollOptions {
  step: string;
  esName: string;
  pod: string;
  to: string;
  /** Pods still waiting after this one, for the operator status. */
  pending: string[];
  /** Fault to inject once the new Pod is created. */
  fault?: 'image-error' | 'crashloop';
  /** Who takes over as elected master if this Pod held it. */
  nextMaster?: string;
  /** Keep the cluster yellow after the node rejoins (replicas on new-version nodes during a major upgrade). */
  stayYellow?: boolean;
  pullSeconds?: number;
  startSeconds?: number;
  traffic?: boolean;
}

/**
 * One node of a rolling upgrade, as the ECK operator orchestrates it for
 * Elasticsearch versions with the node shutdown API: request a restart-type
 * shutdown, delete the Pod once the shutdown is complete, let the StatefulSet
 * controller recreate it from the updated template, wait for it to rejoin,
 * then remove the shutdown record.
 */
export function rollNode(sim: Sim, o: RollOptions): 'ok' | 'image-error' | 'crashloop' {
  const es = sim.es(o.esName);
  const set = setFor(es, o.pod);
  const node = sim.node(o.esName, o.pod);
  if (!node) throw new Error(`no pod ${o.pod}`);
  const k8sNode = node.k8sNode;
  const shards = node.shards ?? 0;
  const wasMaster = node.isElectedMaster;
  const maxUnavail = 'do_not_restart_healthy_node_if_MaxUnavailable_reached';
  const tick = (s: number) => {
    if (o.traffic !== false) sim.traffic(s);
    sim.wait(s);
  };

  sim.setUpgradeQueue(o.esName, [
    { name: o.pod, status: 'PENDING', message: 'Requesting node shutdown (type restart)' },
    ...o.pending.map((name) => ({ name, status: 'PENDING', predicate: maxUnavail, message: 'Waiting for the node being restarted' })),
  ]);
  sim.note(o.step, `Requested a restart-type node shutdown for ${o.pod}`, 'eck-operator', o.pod);
  tick(3);

  sim.note(o.step, `Shutdown of ${o.pod} is complete, deleting the Pod`, 'eck-operator', o.pod);
  sim.setUpgradeQueue(o.esName, [
    { name: o.pod, status: 'DELETED', message: 'Deleting pod for rolling upgrade' },
    ...o.pending.map((name) => ({ name, status: 'PENDING', predicate: maxUnavail })),
  ]);
  node.lifecycle = 'terminating';
  node.ready = false;
  if (shards > 0) es.health = 'yellow';
  if (es.cluster && shards > 0) {
    es.cluster.unassignedShards = Math.max(1, Math.round(shards / 2));
    es.cluster.activeShards -= es.cluster.unassignedShards;
    es.cluster.activeShardsPercent = Math.round((es.cluster.activeShards / (es.cluster.activeShards + es.cluster.unassignedShards)) * 1000) / 10;
  }
  sim.k8s('Normal', 'Killing', `pod/${o.pod}`, 'Stopping container elasticsearch', 'kubelet');
  sim.refreshCluster(o.esName);
  tick(6);

  node.joined = false;
  if (wasMaster) {
    node.isElectedMaster = false;
    const nm = o.nextMaster ? sim.node(o.esName, o.nextMaster) : undefined;
    if (nm) {
      nm.isElectedMaster = true;
      sim.note(o.step, `${nm.name} elected master after ${o.pod} left`, 'elasticsearch', nm.name);
    }
  }
  set.nodes = set.nodes.filter((n) => n.name !== o.pod);
  sim.refreshCluster(o.esName);
  tick(2);

  const fresh: EsNode = {
    ...node,
    phase: 'Pending',
    ready: false,
    lifecycle: 'pending',
    image: `${ES_IMAGE}:${o.to}`,
    version: o.to,
    esVersion: null,
    joined: false,
    isElectedMaster: false,
    restarts: 0,
    startedAt: null,
    shards: 0,
  };
  delete fresh.reason;
  set.nodes.push(fresh);
  set.nodes.sort((a, b) => a.name.localeCompare(b.name, 'en', { numeric: true }));
  sim.note(o.step, `StatefulSet controller recreated ${o.pod} from the updated template`, 'kubernetes', o.pod);
  sim.k8s('Normal', 'SuccessfulCreate', `statefulset/${set.statefulSet}`, `create Pod ${o.pod} in StatefulSet ${set.statefulSet} successful`, 'statefulset-controller');
  sim.k8s('Normal', 'Scheduled', `pod/${o.pod}`, `Successfully assigned ${es.namespace}/${o.pod} to ${k8sNode}`, 'default-scheduler');
  const p = sim.node(o.esName, o.pod) as EsNode;
  tick(2);

  p.lifecycle = 'pulling';
  sim.k8s('Normal', 'Pulling', `pod/${o.pod}`, `Pulling image "${ES_IMAGE}:${o.to}"`, 'kubelet');
  tick(o.pullSeconds ?? 12);

  if (o.fault === 'image-error') {
    p.lifecycle = 'image-error';
    p.reason = 'ImagePullBackOff';
    sim.k8s('Warning', 'Failed', `pod/${o.pod}`, `Failed to pull image "${ES_IMAGE}:${o.to}": not found`, 'kubelet');
    sim.k8s('Warning', 'BackOff', `pod/${o.pod}`, `Back-off pulling image "${ES_IMAGE}:${o.to}"`, 'kubelet');
    sim.setUpgradeQueue(o.esName, [
      { name: o.pod, status: 'PENDING', message: 'Pod is not ready' },
      ...o.pending.map((name) => ({ name, status: 'PENDING', predicate: maxUnavail })),
    ]);
    sim.refreshCluster(o.esName);
    return 'image-error';
  }

  p.lifecycle = 'starting';
  p.phase = 'Running';
  p.startedAt = sim.iso();
  sim.k8s('Normal', 'Pulled', `pod/${o.pod}`, `Successfully pulled image "${ES_IMAGE}:${o.to}"`, 'kubelet');
  sim.k8s('Normal', 'Started', `pod/${o.pod}`, 'Started container elasticsearch', 'kubelet');
  tick((o.startSeconds ?? 22) / 2);
  sim.k8s('Warning', 'Unhealthy', `pod/${o.pod}`, 'Readiness probe failed: Elasticsearch is not ready yet. Check the server logs.', 'kubelet');

  if (o.fault === 'crashloop') {
    tick((o.startSeconds ?? 22) / 2);
    p.lifecycle = 'crashloop';
    p.restarts = 2;
    p.reason = 'CrashLoopBackOff';
    sim.k8s('Warning', 'BackOff', `pod/${o.pod}`, 'Back-off restarting failed container elasticsearch', 'kubelet');
    sim.setUpgradeQueue(o.esName, [
      { name: o.pod, status: 'PENDING', message: 'Pod is not ready' },
      ...o.pending.map((name) => ({ name, status: 'PENDING', predicate: maxUnavail })),
    ]);
    sim.refreshCluster(o.esName);
    return 'crashloop';
  }
  tick((o.startSeconds ?? 22) / 2);

  p.lifecycle = 'running';
  p.ready = true;
  p.joined = true;
  p.esVersion = o.to;
  p.shards = shards;
  if (es.cluster) {
    es.cluster.initializingShards = es.cluster.unassignedShards;
    es.cluster.unassignedShards = 0;
  }
  sim.note(o.step, `${o.pod} rejoined the cluster on ${o.to}`, 'elasticsearch', o.pod);
  sim.refreshCluster(o.esName);
  tick(5);

  if (es.cluster) {
    if (o.stayYellow && shards > 0) {
      es.cluster.unassignedShards = Math.max(1, Math.round(shards / 3));
      es.cluster.initializingShards = 0;
    } else {
      es.cluster.activeShards += es.cluster.initializingShards;
      es.cluster.initializingShards = 0;
      es.cluster.unassignedShards = 0;
    }
    es.cluster.activeShardsPercent = Math.round((es.cluster.activeShards / (es.cluster.activeShards + es.cluster.unassignedShards)) * 1000) / 10;
  }
  if (shards > 0) es.health = o.stayYellow ? 'yellow' : 'green';
  sim.note(o.step, `Removed the completed shutdown record for ${o.pod}`, 'eck-operator', o.pod);
  sim.setUpgradeQueue(o.esName, o.pending.map((name) => ({ name, status: 'PENDING' })));
  tick(3);
  return 'ok';
}

export function kibanaPodName(seed: string, idx: number): string {
  const alphabet = 'bcdfghjklmnpqrstvwxz2456789';
  let h = 0;
  for (const c of `${seed}:${idx}`) h = (h * 31 + c.charCodeAt(0)) >>> 0;
  let rs = '';
  let pod = '';
  for (let i = 0; i < 9; i++) {
    rs += alphabet[h % alphabet.length];
    h = Math.floor(h / alphabet.length) + 7 * (i + 1);
  }
  for (let i = 0; i < 5; i++) {
    pod += alphabet[(h + i * 13) % alphabet.length];
  }
  return `kb01-kb-${rs}-${pod}`;
}

/**
 * Kibana version change: the operator uses the Recreate strategy, so the old
 * Pod stops before the new one starts and Kibana is briefly unavailable.
 */
export function recreateKibana(sim: Sim, step: string, to: string, newPod: string): void {
  const kb = sim.kibana();
  const old = kb.pods[0];
  const k8sNode = old?.k8sNode ?? 'k3d-cluster-agent-0';
  kb.specVersion = to;
  sim.note(step, `Kibana version change: Deployment ${kb.name}-kb uses the Recreate strategy`, 'eck-operator', kb.name);
  sim.wait(2);
  if (old) {
    old.lifecycle = 'terminating';
    old.ready = false;
    kb.health = 'red';
    sim.k8s('Normal', 'ScalingReplicaSet', `deployment/${kb.name}-kb`, `Scaled down replica set ${old.name.replace(/-[^-]+$/, '')} to 0`, 'deployment-controller');
    sim.k8s('Normal', 'Killing', `pod/${old.name}`, 'Stopping container kibana', 'kubelet');
    sim.wait(5);
    kb.pods = [];
    sim.wait(2);
  }
  const pod = kbPod(newPod, to, k8sNode, '');
  pod.lifecycle = 'pending';
  pod.phase = 'Pending';
  pod.ready = false;
  pod.startedAt = null;
  kb.pods = [pod];
  sim.k8s('Normal', 'ScalingReplicaSet', `deployment/${kb.name}-kb`, `Scaled up replica set ${newPod.replace(/-[^-]+$/, '')} to 1`, 'deployment-controller');
  sim.wait(2);
  pod.lifecycle = 'pulling';
  sim.k8s('Normal', 'Pulling', `pod/${newPod}`, `Pulling image "${KB_IMAGE}:${to}"`, 'kubelet');
  sim.wait(10);
  pod.lifecycle = 'starting';
  pod.phase = 'Running';
  pod.startedAt = sim.iso();
  sim.k8s('Normal', 'Started', `pod/${newPod}`, 'Started container kibana', 'kubelet');
  sim.wait(18);
  pod.lifecycle = 'running';
  pod.ready = true;
  kb.statusVersion = to;
  kb.health = 'green';
  sim.note(step, `${newPod} is ready on ${to}`, 'kibana', newPod);
  sim.wait(3);
}
