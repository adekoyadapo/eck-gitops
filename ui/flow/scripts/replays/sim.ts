// Builder for illustrative replays. One FlowState changes over virtual time;
// frames are recorded as the clock moves and after every scheduled change.
// Frames leave FlowState.run empty: the player reduces the replay's events,
// which are pushed exactly as given (see driven.ts).
import type {
  EsNode,
  FlowEvent,
  FlowName,
  FlowState,
  K8sEvent,
  PodState,
  Replay,
  ReplayEvent,
  ReplayFrame,
  ReplayMeta,
} from '../../src/contract.ts';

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

export class Sim {
  t = 0;
  readonly opts: SimOptions;
  readonly base: number;
  readonly state: FlowState;
  readonly frames: ReplayFrame[] = [];
  readonly events: ReplayEvent[] = [];
  readonly rand: () => number;
  private lastFrameT = -1;
  private schedule: { t: number; seq: number; fn: () => void }[] = [];
  private seq = 0;

  constructor(opts: SimOptions) {
    this.opts = opts;
    this.base = Date.parse(opts.recordedAt);
    this.state = structuredClone(opts.initial);
    this.rand = rng(opts.seed ?? 7);
  }

  iso(t = this.t): string {
    return new Date(this.base + t).toISOString().replace(/\.\d{3}Z$/, 'Z');
  }

  /** Runs `fn` when the clock reaches `t` (ms from the start). */
  at(t: number, fn: () => void): void {
    this.schedule.push({ t: Math.max(t, this.t), seq: this.seq++, fn });
    this.schedule.sort((a, b) => a.t - b.t || a.seq - b.seq);
  }

  /**
   * Moves the clock to `target`, running scheduled actions on the way and
   * recording a frame after each, and at least every `tickMs` for traffic.
   */
  advanceTo(target: number, tickMs = 5000): void {
    for (;;) {
      if (this.schedule.length && this.schedule[0].t <= this.t) {
        while (this.schedule.length && this.schedule[0].t <= this.t) this.schedule.shift()!.fn();
        this.frame();
        continue;
      }
      if (this.t >= target) break;
      const next = Math.min(target, this.schedule[0]?.t ?? Infinity, this.t + tickMs);
      this.traffic((next - this.t) / 1000);
      this.t = next;
      if (!(this.schedule.length && this.schedule[0].t <= this.t)) this.frame();
    }
  }

  /** Runs every remaining scheduled action, then holds for `tailMs`. */
  drain(tailMs = 0): void {
    const last = this.schedule.at(-1)?.t ?? this.t;
    this.advanceTo(Math.max(last, this.t) + tailMs);
  }

  /** Appends an event exactly as recorded, at the current clock. */
  push(e: FlowEvent): void {
    const { seq: _seq, ...rest } = e as FlowEvent & { t?: number };
    void _seq;
    this.events.push({ ...rest, t: this.t } as ReplayEvent);
    this.frame();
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

  k8s(type: K8sEvent['type'], reason: string, object: string, message: string, source: string): void {
    this.state.events.push({ ts: this.iso(), type, reason, object, message, source });
    if (this.state.events.length > K8S_EVENT_LIMIT) this.state.events.splice(0, this.state.events.length - K8S_EVENT_LIMIT);
  }

  /**
   * Advances app traffic counters. Rates follow the real runs: about 37
   * operations a second at peak (7048 in the 3m10s bad-tag run) and 7.5 at
   * offpeak (5418 in the 12m50s major run).
   */
  traffic(seconds: number, failRate = 0): void {
    const app = this.state.app;
    if (!app || !app.stats || seconds <= 0) return;
    const up = app.desiredReplicas > 0 && app.readyReplicas > 0;
    const perSec = !up ? 0 : app.trafficMode === 'peak' ? 37 : app.trafficMode === 'offpeak' ? 7.5 : 0;
    const totals = app.stats.totals as Record<string, number>;
    const ops = Math.round(perSec * seconds);
    const failed = Math.round(ops * failRate);
    totals.ok += ops - failed;
    if (failed) totals.failed = (totals.failed ?? 0) + failed;
    app.stats.mode = app.trafficMode;
    const writes = perSec * 0.4;
    for (const es of this.state.elasticsearch) {
      if (es.name === 'es01' && es.docs !== undefined && perSec > 0) es.docs += Math.round(writes * seconds);
    }
  }
}

export function finish(sim: Sim, extra: Partial<ReplayMeta> = {}): Replay {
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
    ...extra,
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

