// Replay engine: pure functions from (replay, t) to what the view shows.
import type { Actor, FlowState, Replay, ReplayEvent, ReplayMeta, RunState, StepStatus } from '../contract.ts';
import { chooseRun } from './run.ts';

/** Index of the last element with t <= at, or -1. Input must be sorted by t. */
export function lastIndexAtOrBefore(items: readonly { t: number }[], at: number): number {
  let lo = 0;
  let hi = items.length - 1;
  let found = -1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (items[mid].t <= at) {
      found = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return found;
}

export function clampTime(replay: Replay, t: number): number {
  if (!Number.isFinite(t)) return 0;
  return Math.min(Math.max(0, t), replay.meta.durationMs);
}

export function frameAt(replay: Replay, t: number): { index: number; state: FlowState } {
  const i = Math.max(0, lastIndexAtOrBefore(replay.frames, t));
  return { index: i, state: replay.frames[i].state };
}

export function eventsUntil(replay: Replay, t: number): ReplayEvent[] {
  return replay.events.slice(0, lastIndexAtOrBefore(replay.events, t) + 1);
}

/** Wall-clock epoch (ms) that corresponds to t = 0 of the replay. */
export function replayEpoch(replay: Replay): number {
  for (const e of replay.events) {
    const n = Date.parse(e.ts);
    if (Number.isFinite(n)) return n - e.t;
  }
  for (const f of replay.frames) {
    const n = Date.parse(f.state.generatedAt);
    if (Number.isFinite(n)) return n - f.t;
  }
  const n = Date.parse(replay.meta.recordedAt);
  return Number.isFinite(n) ? n : 0;
}

export interface ReplaySnapshot {
  t: number;
  now: number;
  state: FlowState;
  frameIndex: number;
  events: ReplayEvent[];
  run: RunState | null;
}

export function snapshotAt(replay: Replay, t: number): ReplaySnapshot {
  const at = clampTime(replay, t);
  const { index, state } = frameAt(replay, at);
  const events = eventsUntil(replay, at);
  return {
    t: at,
    now: replayEpoch(replay) + at,
    state,
    frameIndex: index,
    events,
    run: chooseRun(state.run, events, replay.meta.flow),
  };
}

export interface StepMarker {
  t: number;
  step: string;
  title: string;
  run: string;
  actor?: Actor;
  kind: 'start' | 'failed' | 'rolled-back' | 'end';
  status?: StepStatus;
}

/** Step markers for the scrubber: one per step.start, plus failures and run ends. Titles are per run. */
export function stepMarkers(replay: Replay): StepMarker[] {
  const titles = new Map<string, string>();
  const key = (run: string, step: string) => `${run}\u0000${step}`;
  const out: StepMarker[] = [];
  for (const e of replay.events) {
    if (e.type === 'run.start') {
      const plan = e.data?.plan;
      if (Array.isArray(plan)) {
        for (const p of plan) {
          if (p && typeof p === 'object' && typeof p.id === 'string') titles.set(key(e.run_id, p.id), String(p.title ?? p.id));
        }
      }
    } else if (e.type === 'step.start' && e.step) {
      const title = e.title ?? titles.get(key(e.run_id, e.step)) ?? e.step;
      titles.set(key(e.run_id, e.step), title);
      out.push({ t: e.t, step: e.step, title, run: e.run_id, actor: e.actor, kind: 'start' });
    } else if (e.type === 'step.end' && e.step && (e.status === 'failed' || e.status === 'rolled-back')) {
      out.push({ t: e.t, step: e.step, title: titles.get(key(e.run_id, e.step)) ?? e.step, run: e.run_id, kind: e.status, status: e.status });
    } else if (e.type === 'run.end') {
      out.push({ t: e.t, step: '', title: 'Run finished', run: e.run_id, kind: 'end' });
    }
  }
  if (out.length === 0 && replay.meta.flow === 'ece') {
    const seenStart = new Set<string>();
    const seenFail = new Set<string>();
    let seenEnd = false;
    for (const f of replay.frames) {
      const ece = f.state.ece;
      if (!ece) continue;
      const runKey = ece.planAttemptId ?? 'ece';
      for (const s of ece.steps) {
        if (s.status !== 'pending' && !seenStart.has(s.id)) {
          seenStart.add(s.id);
          out.push({ t: f.t, step: s.id, title: s.label || s.id, run: runKey, actor: s.actor, kind: 'start' });
        }
        if (s.status === 'failed' && !seenFail.has(s.id)) {
          seenFail.add(s.id);
          out.push({ t: f.t, step: s.id, title: s.label || s.id, run: runKey, kind: 'failed', status: 'failed' });
        }
      }
      if (!seenEnd && (ece.planStatus === 'succeeded' || ece.planStatus === 'failed' || ece.planStatus === 'rolled-back')) {
        seenEnd = true;
        out.push({ t: f.t, step: '', title: 'Plan finished', run: runKey, kind: 'end' });
      }
    }
  }
  return out;
}

export function nextMarkerTime(markers: readonly StepMarker[], t: number): number | null {
  for (const m of markers) if (m.kind === 'start' && m.t > t + 1) return m.t;
  return null;
}

export function prevMarkerTime(markers: readonly StepMarker[], t: number): number | null {
  let best: number | null = null;
  for (const m of markers) {
    if (m.kind !== 'start') continue;
    // A short grace window lets "previous" jump past the step that just began.
    if (m.t < t - 750) best = m.t;
  }
  return best;
}

/** Advances the playback clock; stops at the end. */
export function advance(t: number, realDeltaMs: number, speed: number, durationMs: number): { t: number; ended: boolean } {
  const next = t + Math.max(0, realDeltaMs) * Math.max(0, speed);
  if (next >= durationMs) return { t: durationMs, ended: true };
  return { t: next, ended: false };
}

/** The replay list: bundled replays plus the bridge's, where a bridge recording replaces a bundled copy. */
export function mergeReplays(bundled: ReplayMeta[], bridge: ReplayMeta[]): ReplayMeta[] {
  const byId = new Map<string, ReplayMeta>();
  for (const m of bundled) byId.set(m.id, m);
  // Recorded runs come from the bridge; a bridge copy of a bundled replay is the same file.
  for (const m of bridge) if (!byId.has(m.id) || m.source === 'recorded') byId.set(m.id, m);
  // The bridge's own recordings come first; bundled replays keep the manifest order.
  const recorded = new Set(bridge.filter((m) => m.source === 'recorded').map((m) => m.id));
  const list = [...byId.values()];
  return [...list.filter((m) => recorded.has(m.id)).sort((a, b) => b.recordedAt.localeCompare(a.recordedAt)), ...list.filter((m) => !recorded.has(m.id))];
}
