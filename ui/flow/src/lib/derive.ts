// Turns (state, run, events, now) into what the screen says: headline figures,
// the plain-language line, node display states and per-component histories.
import type {
  Actor,
  AppState,
  ElasticsearchState,
  EsNode,
  FlowEvent,
  FlowState,
  Health,
  HelmHistoryEntry,
  HelmState,
  KibanaState,
  NodeSetState,
  PodState,
  ReplayMeta,
  RunState,
  StepState,
} from '../contract.ts';
import { actorLabel, isEceFlow, normalizeEceActor } from './actors.ts';
import { deriveEceView, diffEceStates } from './ece.ts';
import { isObj } from './parse.ts';

export type Tone = 'neutral' | 'info' | 'ok' | 'warn' | 'bad';

export function ms(iso: string | null | undefined): number | null {
  if (!iso) return null;
  const n = Date.parse(iso);
  return Number.isFinite(n) ? n : null;
}

export function healthTone(h: Health | string | null | undefined): Tone {
  if (h === 'green') return 'ok';
  if (h === 'yellow') return 'warn';
  if (h === 'red') return 'bad';
  return 'neutral';
}

export function allNodes(es: ElasticsearchState): EsNode[] {
  return es.nodeSets.flatMap((s) => s.nodes);
}

/** The Elasticsearch cluster the run is about, or the one that is changing. */
export function focusCluster(state: FlowState, run: RunState | null): ElasticsearchState | null {
  const list = state.elasticsearch;
  if (list.length === 0) return null;
  if (run) {
    const targets = new Set(run.steps.map((s) => s.target).filter(Boolean));
    const current = run.steps.find((s) => s.id === run.currentStep);
    if (current?.target) {
      const hit = list.find((e) => e.name === current.target);
      if (hit) return hit;
    }
    const hit = list.find((e) => targets.has(e.name));
    if (hit) return hit;
  }
  return (
    list.find((e) => e.upgradeInProgress.length > 0) ??
    list.find((e) => e.statusVersion !== null && e.statusVersion !== e.specVersion) ??
    list[0]
  );
}

export type ProgressKind = 'on target' | 'ready' | 'restored';

export interface NodeProgress {
  done: number;
  total: number;
  /** Version a node must report to count; null when any version counts (bootstrap). */
  version: string | null;
  kind: ProgressKind;
}

/** Steps after which a run is going back to the version it started from (Helm, kubectl and GitOps ids). */
const BACK_STEPS = new Set(['helm-rollback', 'kubectl-rollback', 'stack-install', 'git-revert', 'restore-rollback']);

export function goingBack(run: RunState | null): boolean {
  return !!run && run.steps.some((s) => BACK_STEPS.has(s.id) && s.status !== 'pending' && s.status !== 'skipped');
}

/** The version nodes should end on in this run; null when any version counts. */
export function runTarget(run: RunState): { version: string | null; kind: ProgressKind } {
  if (run.kind === 'bootstrap') return { version: null, kind: 'ready' };
  if (run.scenario === 'kibana-fail') return { version: run.from ?? run.to ?? null, kind: 'ready' };
  if (run.kind === 'rollback') return { version: run.to ?? null, kind: 'restored' };
  if (goingBack(run) && run.from) return { version: run.from, kind: 'restored' };
  if (run.to) return { version: run.to, kind: 'on target' };
  return { version: null, kind: 'ready' };
}

export function progressTarget(es: ElasticsearchState, run: RunState | null): { version: string | null; kind: ProgressKind } {
  return run ? runTarget(run) : { version: es.specVersion || null, kind: 'on target' };
}

/** A node counts only once it is ready, has joined and reports the version itself. */
export function nodeOnTarget(n: EsNode, version: string | null): boolean {
  if (n.lifecycle !== 'running' || !n.ready || !n.joined) return false;
  return version === null || n.esVersion === version;
}

export function nodeProgress(es: ElasticsearchState, run: RunState | null): NodeProgress {
  const { version, kind } = progressTarget(es, run);
  const total = es.nodeSets.reduce((n, s) => n + Math.max(s.desiredCount, s.nodes.length), 0);
  const done = allNodes(es).filter((n) => nodeOnTarget(n, version)).length;
  return { done, total, version, kind };
}

export function progressPhrase(p: NodeProgress): string {
  if (p.kind === 'ready') return `${p.done} of ${p.total} nodes ready`;
  if (p.kind === 'restored') return `${p.done} of ${p.total} nodes back on ${p.version ?? 'the previous version'}`;
  return `${p.done} of ${p.total} nodes on ${p.version ?? 'the target version'}`;
}

export type NodeVisual =
  | 'running'
  | 'ready'
  | 'rejoined'
  | 'unjoined'
  | 'terminating'
  | 'pending'
  | 'pulling'
  | 'starting'
  | 'image-error'
  | 'crashloop'
  | 'failed'
  | 'absent';

/**
 * How a Pod is drawn. "rejoined" needs the node itself to report the run's
 * target version after joining; a Pod that only carries the new image is not
 * counted as upgraded.
 */
export function podVisual(pod: PodState | EsNode | null, run: RunState | null): NodeVisual {
  if (!pod) return 'absent';
  if (pod.lifecycle !== 'running') return pod.lifecycle;
  const es = 'joined' in pod ? pod : null;
  if (!pod.ready) return 'starting';
  if (es && !es.joined) return 'unjoined';
  const started = ms(pod.startedAt);
  const runStart = ms(run?.startedAt);
  const restartedThisRun = started !== null && runStart !== null && started > runStart;
  if (!restartedThisRun || !run) return 'running';
  const target = runTarget(run).version;
  if (es) {
    if (target !== null && es.esVersion !== target) return 'running';
    const reinstall = run.steps.some(s => s.id === 'stack-install' && (s.status === 'running' || s.status === 'ok'));
    return run.kind === 'bootstrap' || reinstall ? 'ready' : 'rejoined';
  }
  return target === null || pod.version === target ? 'ready' : 'running';
}

export const VISUAL_LABEL: Record<NodeVisual, string> = {
  running: 'Running',
  ready: 'Ready',
  rejoined: 'Rejoined',
  unjoined: 'Not joined',
  terminating: 'Terminating',
  pending: 'Scheduling',
  pulling: 'Pulling',
  starting: 'Starting',
  'image-error': 'Image error',
  crashloop: 'Crash loop',
  failed: 'Failed',
  absent: 'No Pod',
};

export function visualTone(v: NodeVisual): Tone {
  switch (v) {
    case 'running':
    case 'absent':
      return 'neutral';
    case 'ready':
    case 'rejoined':
      return 'ok';
    case 'terminating':
    case 'pending':
    case 'pulling':
    case 'starting':
    case 'unjoined':
      return 'info';
    default:
      return 'bad';
  }
}

export interface NodeSlot {
  key: string;
  name: string;
  node: EsNode | null;
  ordinal: number;
}

/** Pods of a nodeSet in ordinal order, with placeholders for Pods that are being recreated. */
export function nodeSlots(set: NodeSetState): NodeSlot[] {
  const prefix = set.statefulSet ? `${set.statefulSet}-` : '';
  const byOrdinal = new Map<number, EsNode>();
  const extra: EsNode[] = [];
  for (const n of set.nodes) {
    const tail = prefix && n.name.startsWith(prefix) ? n.name.slice(prefix.length) : '';
    const ord = /^\d+$/.test(tail) ? Number(tail) : NaN;
    if (Number.isFinite(ord) && !byOrdinal.has(ord)) byOrdinal.set(ord, n);
    else extra.push(n);
  }
  const count = Math.max(set.desiredCount, byOrdinal.size ? Math.max(...byOrdinal.keys()) + 1 : 0);
  const slots: NodeSlot[] = [];
  for (let i = 0; i < count; i++) {
    const n = byOrdinal.get(i) ?? null;
    if (!n && !prefix) continue;
    slots.push({ key: n?.name ?? `${prefix}${i}`, name: n?.name ?? `${prefix}${i}`, node: n, ordinal: i });
  }
  extra.forEach((n, i) => slots.push({ key: n.name, name: n.name, node: n, ordinal: count + i }));
  return slots;
}

// ---------------------------------------------------------------------------
// App and snapshot readings

export interface AppReading {
  status: 'serving' | 'degraded' | 'errors' | 'stopped' | 'paused' | 'unready' | 'unavailable';
  label: string;
  detail: string;
  tone: Tone;
  /** Operations per second over the sample window, when two samples exist. */
  rate: number | null;
  /** Failed share of the window's operations, in percent. */
  errPct: number | null;
  limitPct: number | null;
}

/** One reading of the app's counters, at a time in ms. */
export interface AppSample {
  at: number;
  app: AppState | null;
}

function statNumber(stats: Record<string, unknown> | undefined, path: string[]): number | null {
  let cur: unknown = stats;
  for (const p of path) {
    if (!isObj(cur)) return null;
    cur = cur[p];
  }
  return typeof cur === 'number' && Number.isFinite(cur) ? cur : null;
}

export interface AppTotals {
  ok: number;
  retriedOk: number;
  failed: number;
}

export function appTotals(app: AppState | null): AppTotals | null {
  if (!app?.stats) return null;
  const ok = statNumber(app.stats, ['totals', 'ok']);
  if (ok === null) return null;
  return {
    ok,
    retriedOk: statNumber(app.stats, ['totals', 'retried-ok']) ?? 0,
    failed: statNumber(app.stats, ['totals', 'failed']) ?? 0,
  };
}

/** Rate and error share from the change in ok + retried-ok + failed between two samples. */
export function trafficWindow(prev: AppSample | null, cur: AppSample): { rate: number; errPct: number | null; seconds: number } | null {
  if (!prev) return null;
  const a = appTotals(prev.app);
  const b = appTotals(cur.app);
  const seconds = (cur.at - prev.at) / 1000;
  if (!a || !b || seconds <= 0) return null;
  const dOk = b.ok - a.ok;
  const dRetried = b.retriedOk - a.retriedOk;
  const dFailed = b.failed - a.failed;
  // Counters went backwards: the app restarted, so this window says nothing.
  if (dOk < 0 || dRetried < 0 || dFailed < 0) return null;
  const total = dOk + dRetried + dFailed;
  return { rate: total / seconds, errPct: total > 0 ? (dFailed / total) * 100 : null, seconds };
}

export const APP_WINDOW_MS = 30_000;

/** The reading to compare with: the latest one at least a window older, else the oldest earlier one. */
export function windowStart(samples: readonly AppSample[], at: number, windowMs = APP_WINDOW_MS): AppSample | null {
  let best: AppSample | null = null;
  for (const x of samples) {
    if (x.at >= at) continue;
    if (x.at <= at - windowMs) best = x;
    else if (!best) best = x;
  }
  return best;
}

/** The error limit the run declares, e.g. "Report the app error rate (limit 1%)". */
export function appLimitPct(run: RunState | null): number | null {
  if (!run) return null;
  for (const s of run.steps) {
    for (const text of [s.title, s.detail ?? '']) {
      const m = /limit (\d+(?:\.\d+)?)\s?%/i.exec(text);
      if (m) return Number(m[1]);
    }
  }
  return null;
}

function pct(v: number): string {
  return `${v < 0.1 && v > 0 ? v.toFixed(2) : v.toFixed(1)}%`;
}

export function readApp(app: AppState | null, prev: AppSample | null = null, at = 0, limitPct: number | null = null): AppReading {
  const none = { rate: null, errPct: null, limitPct };
  if (!app) return { status: 'unavailable', label: 'No data', detail: 'App state not reported', tone: 'neutral', ...none };
  if (app.desiredReplicas === 0) {
    return { status: 'stopped', label: 'Stopped', detail: 'Scaled to zero replicas', tone: 'warn', ...none };
  }
  if (app.readyReplicas === 0) {
    return { status: 'unready', label: 'Not ready', detail: `0 of ${app.desiredReplicas} replicas ready`, tone: 'warn', ...none };
  }
  if (app.trafficMode === 'pause') {
    return { status: 'paused', label: 'Paused', detail: 'Traffic paused', tone: 'warn', ...none };
  }
  const win = trafficWindow(prev, { at, app });
  const p95 = statNumber(app.stats, ['latency_ms', 'p95']);
  const bits: string[] = [];
  if (app.trafficMode) bits.push(`${app.trafficMode} traffic`);
  if (win) bits.push(`${win.rate < 10 ? win.rate.toFixed(1) : Math.round(win.rate)} ops/s`);
  if (p95 !== null) bits.push(`p95 ${p95.toFixed(0)} ms`);
  const errPct = win?.errPct ?? null;
  if (errPct !== null) bits.push(`${pct(errPct)} failed${limitPct !== null ? ` (limit ${limitPct}%)` : ''}`);
  const reading = { rate: win?.rate ?? null, errPct, limitPct };
  if (errPct !== null && limitPct !== null && errPct > limitPct) {
    return { status: 'degraded', label: 'Over limit', detail: bits.join(' · '), tone: 'bad', ...reading };
  }
  if (errPct !== null && errPct > 0 && limitPct === null) {
    return { status: 'errors', label: 'Errors', detail: bits.join(' · '), tone: 'warn', ...reading };
  }
  return { status: 'serving', label: 'Serving', detail: bits.join(' · ') || `${app.readyReplicas} ready`, tone: 'ok', ...reading };
}

export interface SnapshotReading {
  label: string;
  detail: string;
  tone: Tone;
  protectedNow: boolean;
}

export function readSnapshot(state: FlowState, run: RunState | null, now: number): SnapshotReading {
  const s = state.snapshots;
  if (!s) return { label: 'No data', detail: 'Snapshot repository not reported', tone: 'neutral', protectedNow: false };
  const latest = s.latest;
  if (!latest) return { label: 'None', detail: `${s.repository ?? 'repository'} has no snapshots`, tone: 'bad', protectedNow: false };
  const end = ms(latest.endTime) ?? ms(latest.startTime);
  const ago = end !== null ? formatAgo(now - end) : '';
  if (latest.state === 'IN_PROGRESS') {
    return { label: 'Running', detail: latest.name, tone: 'info', protectedNow: false };
  }
  if (latest.state !== 'SUCCESS') {
    return { label: latest.state, detail: latest.name, tone: 'bad', protectedNow: false };
  }
  const runStart = ms(run?.startedAt);
  const fromRun = runStart !== null && end !== null && end >= runStart;
  return {
    label: 'Protected',
    detail: fromRun ? `taken this run · ${ago}` : `last ${ago}`,
    tone: fromRun ? 'ok' : 'info',
    protectedNow: true,
  };
}

// ---------------------------------------------------------------------------
// Formatting

export function formatDuration(msVal: number): string {
  if (!Number.isFinite(msVal) || msVal < 0) msVal = 0;
  const s = Math.floor(msVal / 1000);
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  const mm = String(m).padStart(h ? 2 : 1, '0');
  const ss = String(sec).padStart(2, '0');
  return h ? `${h}:${mm}:${ss}` : `${mm}:${ss}`;
}

export function formatAgo(msVal: number): string {
  if (!Number.isFinite(msVal)) return '';
  const s = Math.max(0, Math.round(msVal / 1000));
  if (s < 60) return `${s}s ago`;
  const m = Math.round(s / 60);
  if (m < 60) return `${m} min ago`;
  const h = Math.round(m / 60);
  if (h < 48) return `${h} h ago`;
  return `${Math.round(h / 24)} d ago`;
}

export function runElapsed(run: RunState | null, now: number): number | null {
  const start = ms(run?.startedAt);
  if (start === null) return null;
  const end = ms(run?.endedAt) ?? now;
  return Math.max(0, end - start);
}

// ---------------------------------------------------------------------------
// Plain-language line

const GERUNDS: Record<string, string> = {
  run: 'Running', stop: 'Stopping', commit: 'Committing', set: 'Setting', get: 'Getting',
  put: 'Putting', roll: 'Rolling', take: 'Taking', make: 'Making', create: 'Creating',
  restore: 'Restoring', reinstall: 'Reinstalling', uninstall: 'Uninstalling', install: 'Installing',
  verify: 'Verifying', apply: 'Applying', point: 'Pointing', push: 'Pushing', switch: 'Switching',
  upgrade: 'Upgrading', recreate: 'Recreating', delete: 'Deleting', scale: 'Scaling',
  restart: 'Restarting', reconcile: 'Reconciling', detect: 'Detecting', bump: 'Bumping',
  check: 'Checking', start: 'Starting', wait: 'Waiting', sync: 'Syncing', update: 'Updating',
  validate: 'Validating', record: 'Recording', resume: 'Resuming', remove: 'Removing',
};

export function toGerund(title: string): string {
  const m = /^([A-Za-z]+)(.*)$/.exec(title.trim());
  if (!m) return title;
  const verb = m[1].toLowerCase();
  const g = GERUNDS[verb];
  if (g) return g + m[2];
  return title;
}

function lifecyclePhrase(n: EsNode): string | null {
  switch (n.lifecycle) {
    case 'terminating':
      return `${n.name} is shutting down`;
    case 'pending':
      return `${n.name} is waiting to be scheduled`;
    case 'pulling':
      return `${n.name} is pulling ${n.version ? `the ${n.version} image` : 'its image'}`;
    case 'starting':
      return `${n.name} is starting${n.version ? ` with the ${n.version} image` : ''}`;
    case 'image-error':
      return `${n.name} cannot pull its image${n.reason ? ` (${n.reason})` : ''}`;
    case 'crashloop':
      return `${n.name} keeps crashing${n.reason ? ` (${n.reason})` : ''}`;
    case 'failed':
      return `${n.name} failed${n.reason ? ` (${n.reason})` : ''}`;
    case 'running':
      if (!n.ready) return `${n.name} is running but not ready`;
      if (!n.joined) return `${n.name} is ready but has not joined the cluster`;
      return null;
  }
}

/** What the Kibana Pods show; never a state that is not in the data. */
export function kibanaPhrase(kb: KibanaState | null): string | null {
  if (!kb) return null;
  const bad = kb.pods.find((p) => p.lifecycle === 'crashloop' || p.lifecycle === 'image-error' || p.lifecycle === 'failed');
  if (bad) return `Kibana Pod ${bad.name} cannot start${bad.reason ? ` (${bad.reason})` : ''}`;
  const moving = kb.pods.find((p) => p.lifecycle !== 'running' || !p.ready);
  if (moving) {
    const what = moving.lifecycle === 'terminating' ? 'is shutting down' : moving.lifecycle === 'running' ? 'is running but not ready' : `is ${moving.lifecycle}`;
    return `Kibana Pod ${moving.name} ${what}${moving.version && moving.lifecycle !== 'terminating' ? ` (${moving.version} image)` : ''}`;
  }
  if (kb.pods.length === 0) return `No Kibana Pod is reported for ${kb.name}`;
  return null;
}

export interface Narrative {
  text: string;
  tone: Tone;
}

function appPhrase(app: AppReading): string {
  switch (app.status) {
    case 'serving':
      return ' The search app is serving traffic.';
    case 'stopped':
      return ' The search app is scaled to zero.';
    case 'paused':
      return ' The search app has traffic paused.';
    case 'unready':
      return ' The search app has no ready replicas.';
    case 'degraded':
      return ` The search app's failure rate is ${app.errPct?.toFixed(1)}%, above its ${app.limitPct}% limit.`;
    case 'errors':
      return ` The search app reports failures (${app.errPct?.toFixed(1)}%).`;
    default:
      return '';
  }
}

export function narrate(state: FlowState, run: RunState | null, mode: 'live' | 'replay', app: AppReading = readApp(state.app)): Narrative {
  if (isEceFlow(state.flow, state, run)) {
    const ece = deriveEceView(state, run, Date.now());
    const trafficNote = ece.traffic?.mode
      ? ` Traffic is ${ece.traffic.mode} (${ece.traffic.ok} ok, ${ece.traffic.err} err).`
      : '';
    if (ece.degraded && ece.apiError && !ece.failedPlan) {
      return { text: `ECE API polling degraded: ${ece.apiError}`, tone: 'warn' };
    }
    if (ece.failedPlan) {
      const kept = ece.failedPlan.stayedOnPreviousVersion
        ? ` Still live on previous version ${ece.failedPlan.liveVersion ?? 'unknown'}${ece.healthy ? ' (healthy)' : ''}.`
        : '';
      const where = ece.failedPlan.failedStepLabel ? ` at "${ece.failedPlan.failedStepLabel}"` : '';
      return { text: `Plan failed${where}: ${ece.failedPlan.error}.${kept}${trafficNote}`, tone: 'bad' };
    }
    if (ece.planStatus === 'rolled-back') {
      return {
        text: `Plan rolled back. ${ece.deploymentName} remains on ${ece.currentVersion ?? ece.previousVersion ?? 'previous version'}${ece.healthy ? ' (healthy)' : ''}.${trafficNote}`,
        tone: 'warn',
      };
    }
    if (ece.planStatus === 'running') {
      const running = ece.steps.find((s) => s.status === 'running');
      const hop = ece.hopKind ? ` (${ece.hopKind})` : '';
      const ver = ece.currentVersion && ece.targetVersion && ece.currentVersion !== ece.targetVersion ? ` ${ece.currentVersion} → ${ece.targetVersion}${hop}` : '';
      if (running) {
        return {
          text: `${actorLabel(running.actor)}: ${toGerund(running.label)}${ver}.${trafficNote}`,
          tone: 'info',
        };
      }
      return { text: `ECE plan change${ver} in progress across ${ece.zoneCount || 1} zone${ece.zoneCount === 1 ? '' : 's'}.${trafficNote}`, tone: 'info' };
    }
    if (ece.planStatus === 'succeeded') {
      return {
        text: `Plan succeeded. ${ece.deploymentName} is ${ece.healthy ? 'healthy' : 'unhealthy'} on ${ece.currentVersion ?? ece.targetVersion ?? 'target version'} across ${ece.zoneCount || 1} zone${ece.zoneCount === 1 ? '' : 's'}.${trafficNote}`,
        tone: ece.healthy ? 'ok' : 'warn',
      };
    }
    if (!state.ece && !run && state.elasticsearch.length === 0) {
      return { text: mode === 'live' ? 'Connected. Waiting for ECE deployment data.' : 'Pick a replay to start.', tone: 'neutral' };
    }
    return {
      text: `${ece.deploymentName} is ${ece.healthy ? 'healthy' : 'unhealthy'} on version ${ece.currentVersion ?? 'unknown'} (${ece.zoneCount || 1} zone${ece.zoneCount === 1 ? '' : 's'}). No plan change in progress.${trafficNote}`,
      tone: ece.healthy ? 'ok' : 'warn',
    };
  }

  const es = focusCluster(state, run);
  const appLine = appPhrase(app);

  if (!run) {
    if (!es) return { text: mode === 'live' ? 'Connected. Waiting for cluster data.' : 'Pick a replay to start.', tone: 'neutral' };
    return { text: `${es.name} reports version ${es.statusVersion ?? 'unknown'} and health ${es.health}. No run is in progress.${appLine}`, tone: healthTone(es.health) };
  }

  const prog = es ? nodeProgress(es, run) : null;
  const progLine = prog && prog.total ? ` ${progressPhrase(prog)}.` : '';
  const failed = failedStepOf(run);
  if (run.status !== 'running') {
    if (run.status === 'ok') {
      const what = run.kind === 'bootstrap' ? 'Bootstrap finished' : 'Finished';
      return { text: `${what}.${progLine}${es ? ` ${es.name} health ${es.health}.` : ''}${appLine}`, tone: 'ok' };
    }
    if (run.status === 'rolled-back') {
      return {
        text: `Run ended as rolled back.${es ? ` ${es.name} reports version ${es.statusVersion ?? 'unknown'}, health ${es.health}.` : ''}${appLine}`,
        tone: 'warn',
      };
    }
    return { text: `Failed at "${failed?.title ?? 'a step'}"${failed?.detail ? `: ${failed.detail}` : '.'}`, tone: 'bad' };
  }

  const current = run.steps.find((s) => s.id === run.currentStep) ?? null;
  const expectedFail = [...run.steps].reverse().find((s) => s.status === 'failed' && s.expect === 'failed');

  if (failed && current && current.id !== failed.id) {
    return { text: `${actorLabel(current.actor)}: ${toGerund(current.title)}, after "${failed.title}" failed.${appLine}`, tone: 'warn' };
  }

  if (es) {
    const moving = allNodes(es).map(lifecyclePhrase).find(Boolean);
    if (moving) {
      const tone: Tone = allNodes(es).some((n) => n.lifecycle === 'image-error' || n.lifecycle === 'crashloop' || n.lifecycle === 'failed') ? 'bad' : 'info';
      return { text: `${moving}.${progLine}${appLine}`, tone };
    }
  }
  const kb = kibanaPhrase(state.kibana);
  if (kb && current && (current.actor === 'eck-operator' || current.actor === 'kibana')) {
    return { text: `${kb}.${appLine}`, tone: kb.includes('cannot') ? 'bad' : 'info' };
  }
  if (current) {
    const after = expectedFail && expectedFail.id !== current.id ? ` "${expectedFail.title}" failed, as this scenario expects.` : '';
    return { text: `${actorLabel(current.actor)}: ${toGerund(current.title)}.${after}${progLine}${appLine}`, tone: 'info' };
  }
  return { text: `Run in progress.${progLine}${appLine}`, tone: 'info' };
}

function failedStepOf(run: RunState): StepState | null {
  return run.steps.find((s) => s.status === 'failed' && s.expect !== 'failed') ?? null;
}

// ---------------------------------------------------------------------------
// Focus actor for the request animation

export interface Focus {
  actor: Actor;
  from: Actor | null;
  key: string;
  label: string;
}

export function focusActor(run: RunState | null, events: readonly FlowEvent[], flow?: string | null): Focus | null {
  const ece = flow === 'ece' || run?.flow === 'ece';
  const mapActor = (a: Actor | null | undefined): Actor | null => (ece ? normalizeEceActor(a) : (a ?? null));
  if (!run || run.status !== 'running') return null;
  const seen: { actor: Actor; key: string; label: string }[] = [];
  for (let i = 0; i < events.length; i++) {
    const e = events[i];
    const act = mapActor(e.actor);
    if (e.run_id !== run.id || !act) continue;
    if (e.type === 'step.start' || e.type === 'note') {
      seen.push({ actor: act, key: `${e.seq ?? i}:${e.ts}`, label: e.type === 'note' ? (e.detail ?? '') : (e.title ?? e.step ?? '') });
    }
  }
  if (seen.length === 0) {
    const cur = run.steps.find((s) => s.id === run.currentStep);
    const act = mapActor(cur?.actor);
    return act && cur ? { actor: act, from: ece && act === 'ece-api' ? 'engineer' : null, key: cur.id, label: cur.title } : null;
  }
  const last = seen[seen.length - 1];
  let from: Actor | null = null;
  for (let i = seen.length - 2; i >= 0; i--) {
    if (seen[i].actor !== last.actor) {
      from = seen[i].actor;
      break;
    }
  }
  if (!from && ece && last.actor === 'ece-api') from = 'engineer';
  return { actor: last.actor, from, key: last.key, label: last.label };
}

// ---------------------------------------------------------------------------
// Observed actions: what changed between two states, per component

export interface ObservedAction {
  ts: string;
  component: string;
  label: string;
  tone: Tone;
}

export function podComponent(name: string): string {
  return `pod:${name}`;
}

function podMap(state: FlowState): Map<string, { pod: PodState; es?: EsNode; owner: string }> {
  const m = new Map<string, { pod: PodState; es?: EsNode; owner: string }>();
  for (const es of state.elasticsearch) for (const n of allNodes(es)) m.set(n.name, { pod: n, es: n, owner: `es:${es.name}` });
  if (state.kibana) for (const p of state.kibana.pods) m.set(p.name, { pod: p, owner: `kb:${state.kibana.name}` });
  if (state.operator?.pod) m.set(state.operator.pod.name, { pod: state.operator.pod, owner: 'operator' });
  return m;
}

export function diffStates(prev: FlowState | null, next: FlowState, ts: string): ObservedAction[] {
  const out: ObservedAction[] = [];
  if (!prev) return out;
  const a = podMap(prev);
  const b = podMap(next);
  for (const [name, { pod, es }] of b) {
    const comp = podComponent(name);
    const old = a.get(name);
    if (!old) {
      out.push({ ts, component: comp, label: `Pod created${pod.version ? ` with the ${pod.version} image` : ''}`, tone: 'info' });
      continue;
    }
    const o = old.pod;
    if (o.lifecycle !== pod.lifecycle) {
      const v = pod.version ?? '';
      const label: Record<string, string> = {
        terminating: 'Pod terminating',
        pending: 'Pod waiting to be scheduled',
        pulling: `Pulling image ${v}`.trim(),
        starting: `Container starting on ${v}`.trim(),
        running: `Running on ${v}`.trim(),
        'image-error': `Image pull failed${pod.reason ? `: ${pod.reason}` : ''}`,
        crashloop: `Crash loop${pod.reason ? `: ${pod.reason}` : ''}`,
        failed: `Pod failed${pod.reason ? `: ${pod.reason}` : ''}`,
      };
      const tone: Tone = pod.lifecycle === 'image-error' || pod.lifecycle === 'crashloop' || pod.lifecycle === 'failed' ? 'bad' : 'info';
      out.push({ ts, component: comp, label: label[pod.lifecycle] ?? pod.lifecycle, tone });
    } else if (o.version !== pod.version && pod.version) {
      out.push({ ts, component: comp, label: `Image changed to ${pod.version}`, tone: 'info' });
    }
    const oe = old.es;
    if (es && oe) {
      if (!oe.joined && es.joined) out.push({ ts, component: comp, label: `Joined the cluster${es.esVersion ? ` on ${es.esVersion}` : ''}`, tone: 'ok' });
      if (oe.joined && !es.joined) out.push({ ts, component: comp, label: 'Left the cluster', tone: 'info' });
      if (!oe.isElectedMaster && es.isElectedMaster) out.push({ ts, component: comp, label: 'Elected master', tone: 'info' });
    }
  }
  for (const name of a.keys()) {
    if (!b.has(name)) out.push({ ts, component: podComponent(name), label: 'Pod deleted', tone: 'info' });
  }
  for (const es of next.elasticsearch) {
    const old = prev.elasticsearch.find((x) => x.name === es.name);
    if (!old) continue;
    const comp = `es:${es.name}`;
    if (old.health !== es.health) out.push({ ts, component: comp, label: `Health ${old.health} → ${es.health}`, tone: healthTone(es.health) });
    if (old.specVersion !== es.specVersion) out.push({ ts, component: comp, label: `Desired version ${old.specVersion} → ${es.specVersion}`, tone: 'info' });
    if (old.phase !== es.phase && es.phase) out.push({ ts, component: comp, label: `Phase ${es.phase}`, tone: 'neutral' });
    if (old.statusVersion !== es.statusVersion && es.statusVersion) out.push({ ts, component: comp, label: `Reports version ${es.statusVersion}`, tone: 'ok' });
  }
  if (prev.kibana && next.kibana) {
    const comp = `kb:${next.kibana.name}`;
    if (prev.kibana.specVersion !== next.kibana.specVersion) out.push({ ts, component: comp, label: `Desired version ${prev.kibana.specVersion} → ${next.kibana.specVersion}`, tone: 'info' });
    if (prev.kibana.health !== next.kibana.health) out.push({ ts, component: comp, label: `Health ${prev.kibana.health} → ${next.kibana.health}`, tone: healthTone(next.kibana.health) });
  }
  if (prev.app && next.app) {
    if (prev.app.trafficMode !== next.app.trafficMode && next.app.trafficMode) out.push({ ts, component: 'app', label: `Traffic set to ${next.app.trafficMode}`, tone: 'info' });
    if (prev.app.desiredReplicas !== next.app.desiredReplicas) out.push({ ts, component: 'app', label: `Scaled to ${next.app.desiredReplicas} replicas`, tone: next.app.desiredReplicas === 0 ? 'warn' : 'info' });
  }
  if (next.snapshots?.latest && next.snapshots.latest.name !== prev.snapshots?.latest?.name) {
    out.push({ ts, component: 'snapshots', label: `Snapshot ${next.snapshots.latest.name} ${next.snapshots.latest.state}`, tone: 'info' });
  } else if (next.snapshots?.latest && prev.snapshots?.latest && next.snapshots.latest.state !== prev.snapshots.latest.state) {
    out.push({ ts, component: 'snapshots', label: `Snapshot ${next.snapshots.latest.name} ${next.snapshots.latest.state}`, tone: next.snapshots.latest.state === 'SUCCESS' ? 'ok' : 'info' });
  }
  for (const eceAct of diffEceStates(prev, next, ts)) out.push(eceAct);
  return out;
}

/** Observed actions across a whole replay, each tagged with its frame time. */
export function observeFrames(frames: readonly { t: number; state: FlowState }[]): (ObservedAction & { t: number })[] {
  const out: (ObservedAction & { t: number })[] = [];
  for (let i = 1; i < frames.length; i++) {
    const f = frames[i];
    for (const a of diffStates(frames[i - 1].state, f.state, f.state.generatedAt)) out.push({ ...a, t: f.t });
  }
  return out;
}

// ---------------------------------------------------------------------------
// Component history for hover cards

export interface ComponentAction {
  ts: string;
  label: string;
  detail?: string;
  status?: StepState['status'];
  source: 'step' | 'note' | 'observed';
  actor?: Actor | null;
  current: boolean;
  tone: Tone;
}

export interface ComponentMatcher {
  id: string;
  targets: string[];
  prefixes?: string[];
  actors?: Actor[];
  /** Notes written by these actors match whatever their target. */
  noteActors?: Actor[];
  stepPattern?: RegExp;
}

function matches(m: ComponentMatcher, target: string | undefined, actor: Actor | null | undefined, stepId?: string, title?: string): boolean {
  if (target) {
    if (m.targets.includes(target)) return true;
    if (m.prefixes?.some((p) => target.startsWith(p))) return true;
  }
  if (actor && m.actors?.includes(actor)) return true;
  if (m.stepPattern && ((stepId && m.stepPattern.test(stepId)) || (title && m.stepPattern.test(title)))) return true;
  return false;
}

function stepTone(s: StepState['status']): Tone {
  switch (s) {
    case 'ok':
      return 'ok';
    case 'failed':
      return 'bad';
    case 'rolled-back':
      return 'warn';
    case 'running':
      return 'info';
    default:
      return 'neutral';
  }
}

function sameMoment(a: string, b: string): boolean {
  const x = ms(a);
  const y = ms(b);
  return x !== null && y !== null ? Math.abs(x - y) < 1500 : a === b;
}

/**
 * History of one component for the current run: matching steps, notes and
 * observed changes since the run started, duplicates merged. Only a step that
 * is still running is marked current.
 */
export function componentActions(
  m: ComponentMatcher,
  run: RunState | null,
  observed: readonly ObservedAction[],
): ComponentAction[] {
  const out: ComponentAction[] = [];
  const since = ms(run?.startedAt);
  if (run) {
    for (const s of run.steps) {
      const stepHit = matches(m, s.target, s.actor, s.id, s.title);
      if (stepHit && s.status !== 'pending' && s.status !== 'skipped') {
        out.push({
          ts: s.startedAt ?? s.endedAt ?? '',
          label: s.title,
          detail: s.detail,
          status: s.status,
          source: 'step',
          actor: s.actor,
          current: s.status === 'running' && run.status === 'running',
          tone: stepTone(s.status),
        });
      }
      for (const n of s.notes) {
        const byActor = !!n.actor && !!m.noteActors?.includes(n.actor);
        if (byActor || matches(m, n.target, n.actor && !n.target ? n.actor : null) || (stepHit && !n.target)) {
          out.push({ ts: n.ts, label: n.detail, source: 'note', actor: n.actor ?? s.actor, current: false, tone: 'neutral' });
        }
      }
    }
  }
  for (const o of observed) {
    if (o.component !== m.id) continue;
    const t = ms(o.ts);
    if (since !== null && t !== null && t < since) continue;
    out.push({ ts: o.ts, label: o.label, source: 'observed', current: false, tone: o.tone });
  }
  out.sort((a, b) => (ms(a.ts) ?? 0) - (ms(b.ts) ?? 0));
  const merged: ComponentAction[] = [];
  for (const a of out) {
    const dup = merged.find((x) => x.label === a.label && sameMoment(x.ts, a.ts));
    if (dup) {
      dup.current ||= a.current;
      continue;
    }
    const prev = merged[merged.length - 1];
    if (prev && prev.label === a.label && prev.source === a.source && a.source === 'observed') continue;
    merged.push(a);
  }
  return merged;
}

// ---------------------------------------------------------------------------
// Helm history

/** The release shown by default: eck-stack when present. */
export function defaultRelease(helm: HelmState | null): string | null {
  if (!helm) return null;
  return helm.releases.find((r) => r.name === 'eck-stack')?.name ?? helm.releases[0]?.name ?? null;
}

/** Every revision of one release, oldest first. */
export function releaseHistory(helm: HelmState | null, release: string | null): HelmHistoryEntry[] {
  if (!helm || !release) return [];
  return helm.history.filter((h) => h.release === release).sort((a, b) => a.revision - b.revision);
}

/** Which delivery view belongs to the flow on screen. A Helm release on the GitOps path (Gitea) does not make it a Helm flow. */
export function deliveryKind(view: { flow: string | null; state: FlowState }): 'argocd' | 'helm' | 'kubectl' | 'ece' | null {
  if (view.flow === 'gitops') return view.state.argocd ? 'argocd' : null;
  if (view.flow === 'helm') return view.state.helm ? 'helm' : null;
  if (view.flow === 'kubectl') return view.state.kubectl ? 'kubectl' : null;
  if (view.flow === 'ece') return view.state.ece ? 'ece' : null;
  return view.state.argocd ? 'argocd' : view.state.helm ? 'helm' : view.state.kubectl ? 'kubectl' : view.state.ece ? 'ece' : null;
}

// ---------------------------------------------------------------------------
// Replay provenance badge ("Recorded run", "Synthetic replay", or illustrative)

export interface ReplayBadgeInfo {
  main: string;
  sub: string;
  dataSource: 'recorded' | 'synthetic' | 'illustrative' | 'based-on';
  tooltip?: string;
}

export function cleanSyntheticOrigin(origin?: string): string | null {
  if (!origin) return null;
  const trimmed = origin.trim();
  if (!trimmed) return null;
  const unwrapped = /^synthetic\s*\((.+)\)$/i.exec(trimmed);
  return unwrapped ? unwrapped[1].trim() : trimmed;
}

export function replayBadgeInfo(meta: ReplayMeta | null): ReplayBadgeInfo {
  const src = meta?.source ?? 'illustrative';
  const date = meta?.recordedAt ? meta.recordedAt.slice(0, 10) : '';
  const tooltip = [
    meta?.origin ? `Origin: ${meta.origin}.` : '',
    meta?.basedOn ? `Step events from run ${meta.basedOn} of the ${meta.flow === 'ece' ? 'ECE' : 'Helm'} path.` : '',
    meta?.note ?? '',
  ]
    .filter(Boolean)
    .join(' ') || undefined;

  if (src === 'synthetic') {
    const originText = cleanSyntheticOrigin(meta?.origin);
    return {
      main: 'Synthetic replay',
      sub: originText ? `${originText}${date ? ` · ${date}` : ''}` : (date || 'simulated run'),
      dataSource: 'synthetic',
      tooltip,
    };
  }

  if (src === 'recorded') {
    const origin = meta?.origin?.trim();
    let sub: string;
    if (origin) {
      sub = date && !origin.includes(date) ? `${origin} · ${date}` : origin;
    } else {
      const parts = [meta?.basedOn ? `run ${meta.basedOn}` : '', date].filter(Boolean);
      sub = parts.join(' · ') || 'live capture';
    }
    return {
      main: 'Recorded run',
      sub,
      dataSource: 'recorded',
      tooltip,
    };
  }

  const sub = meta?.basedOn
    ? 'real step events · cluster simulated'
    : meta?.title.startsWith('Hypothetical')
      ? 'hypothetical · not a real run'
      : 'illustrative · not a real run';
  return {
    main: 'Replay',
    sub,
    dataSource: meta?.basedOn ? 'based-on' : 'illustrative',
    tooltip,
  };
}
