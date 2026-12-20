// Builds RunState from step events, the same way the bridge does, so a replay
// and a live run go through one code path. The bridge's own RunState (in
// FlowState.run) is used when the events for that run are not available.
import type { FlowEvent, RunState, RunStatus, StepState, StepStatus } from '../contract.ts';
import { isObj, parsePlan } from './parse.ts';

function newStep(id: string, ev?: FlowEvent): StepState {
  return {
    id,
    title: ev?.title ?? id,
    actor: ev?.actor ?? null,
    target: ev?.target,
    status: 'pending',
    startedAt: null,
    endedAt: null,
    notes: [],
  };
}

function toRunStatus(s: FlowEvent['status']): RunStatus {
  return s === 'failed' || s === 'rolled-back' ? s : 'ok';
}

function toStepStatus(s: FlowEvent['status'], d: StepStatus): StepStatus {
  return s === 'running' || s === 'ok' || s === 'failed' || s === 'skipped' || s === 'rolled-back' ? s : d;
}

/** Index of the last run.start in the list (optionally for one run id). */
function lastRunStart(events: readonly FlowEvent[], runId?: string): number {
  for (let i = events.length - 1; i >= 0; i--) {
    const e = events[i];
    if (e.type === 'run.start' && (runId === undefined || e.run_id === runId)) return i;
  }
  return -1;
}

export function reduceRun(events: readonly FlowEvent[], runId?: string): RunState | null {
  const start = lastRunStart(events, runId);
  if (start < 0) return null;
  const head = events[start];
  const data = isObj(head.data) ? head.data : {};
  const plan = parsePlan(data.plan);
  const run: RunState = {
    id: head.run_id,
    flow: head.flow,
    kind: typeof data.kind === 'string' ? data.kind : 'run',
    scenario: typeof data.scenario === 'string' && data.scenario ? data.scenario : undefined,
    title: head.title ?? head.run_id,
    from: typeof data.from === 'string' && data.from ? data.from : undefined,
    to: typeof data.to === 'string' && data.to ? data.to : undefined,
    status: 'running',
    startedAt: head.ts,
    endedAt: null,
    currentStep: null,
    steps: plan.map((p) => ({
      id: p.id,
      title: p.title,
      actor: p.actor,
      target: p.target,
      explain: p.explain,
      status: 'pending' as StepStatus,
      startedAt: null,
      endedAt: null,
      notes: [],
    })),
  };
  const byId = new Map(run.steps.map((s) => [s.id, s]));
  const find = (id: string, ev: FlowEvent): StepState => {
    let s = byId.get(id);
    if (!s) {
      s = newStep(id, ev);
      run.steps.push(s);
      byId.set(id, s);
    }
    return s;
  };

  for (let i = start + 1; i < events.length; i++) {
    const ev = events[i];
    if (ev.run_id !== run.id) continue;
    switch (ev.type) {
      case 'step.start': {
        if (!ev.step) break;
        const s = find(ev.step, ev);
        s.status = toStepStatus(ev.status, 'running');
        s.startedAt = ev.ts || s.startedAt;
        s.endedAt = null;
        if (ev.title) s.title = ev.title;
        if (ev.actor) s.actor = ev.actor;
        if (ev.target) s.target = ev.target;
        if (ev.command) s.command = ev.command;
        if (ev.detail) s.detail = ev.detail;
        run.currentStep = s.id;
        break;
      }
      case 'step.end': {
        if (!ev.step) break;
        const s = find(ev.step, ev);
        s.status = toStepStatus(ev.status, 'ok');
        if (s.status === 'running') break;
        s.endedAt = ev.ts || s.endedAt;
        if (!s.startedAt && s.status !== 'skipped') s.startedAt = s.endedAt;
        if (ev.detail) s.detail = ev.detail;
        if (ev.command && !s.command) s.command = ev.command;
        if (run.currentStep === s.id) {
          const stillRunning = [...run.steps].reverse().find((x) => x.status === 'running');
          run.currentStep = stillRunning ? stillRunning.id : null;
        }
        break;
      }
      case 'note': {
        if (!ev.detail) break;
        const id = ev.step ?? run.currentStep;
        if (!id) break;
        const s = find(id, ev);
        s.notes.push({ ts: ev.ts, detail: ev.detail, actor: ev.actor, target: ev.target });
        break;
      }
      case 'run.end': {
        run.status = toRunStatus(ev.status);
        run.endedAt = ev.ts || null;
        run.currentStep = null;
        break;
      }
      case 'run.start':
        break;
    }
  }
  return run;
}

function startedMs(r: RunState): number {
  const n = Date.parse(r.startedAt);
  return Number.isFinite(n) ? n : 0;
}

/**
 * Picks the run to show: the one rebuilt from events when they cover it (they
 * are finer grained), otherwise the bridge's RunState. When the two disagree on
 * which run is current, the one that started later wins.
 */
export function chooseRun(stateRun: RunState | null, events: readonly FlowEvent[]): RunState | null {
  const reduced = reduceRun(events);
  if (!reduced) return stateRun;
  if (!stateRun) return reduced;
  if (stateRun.id === reduced.id) {
    if (reduced.steps.length === 0 && stateRun.steps.length > 0) return { ...reduced, steps: stateRun.steps };
    return reduced;
  }
  return startedMs(stateRun) > startedMs(reduced) ? stateRun : reduced;
}

function sameEvent(a: FlowEvent, b: FlowEvent): boolean {
  return a.ts === b.ts && a.type === b.type && a.step === b.step && a.run_id === b.run_id && a.detail === b.detail;
}

export const EVENT_BUFFER_LIMIT = 5000;

/**
 * Appends events read from the bridge. events.jsonl may be truncated or
 * deleted at any time, which restarts seq at 1: when an incoming event reuses a
 * seq we already hold for a different event, the buffer is replaced.
 */
export function appendEvents(
  buffer: readonly FlowEvent[],
  incoming: readonly FlowEvent[],
): { events: FlowEvent[]; reset: boolean } {
  let out = buffer.slice();
  let reset = false;
  for (const ev of incoming) {
    const lastSeq = out.length ? (out[out.length - 1].seq ?? 0) : 0;
    if (ev.seq !== undefined && lastSeq > 0 && ev.seq <= lastSeq) {
      const held = out.find((x) => x.seq === ev.seq);
      if (held && sameEvent(held, ev)) continue;
      out = [ev];
      reset = true;
      continue;
    }
    if (ev.seq === undefined && out.some((x) => sameEvent(x, ev))) continue;
    out.push(ev);
  }
  if (out.length > EVENT_BUFFER_LIMIT) out = out.slice(out.length - EVENT_BUFFER_LIMIT);
  return { events: out, reset };
}

export function lastSeq(events: readonly FlowEvent[]): number {
  for (let i = events.length - 1; i >= 0; i--) {
    const s = events[i].seq;
    if (s !== undefined) return s;
  }
  return 0;
}
