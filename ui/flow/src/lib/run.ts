// Builds RunState from step events with the bridge's own rules
// (tools/flow/flow_runs.py), so a replay without bridge state and a live run
// read the same. When the bridge sends a RunState for the same run, that one
// is the source of truth (chooseRun).
import type { FlowEvent, FlowName, RunState, RunStatus, StepNote, StepState, StepStatus } from '../contract.ts';
import { isObj, parsePlan } from './parse.ts';

const NOTE_LIMIT = 200;

function newStep(id: string): StepState {
  return { id, title: id, actor: null, status: 'pending', startedAt: null, endedAt: null, notes: [] };
}

function text(v: unknown): string | undefined {
  return typeof v === 'string' && v !== '' ? v : undefined;
}

function toRunStatus(s: FlowEvent['status']): RunStatus {
  return s === 'failed' || s === 'rolled-back' ? s : 'ok';
}

function toEndStatus(s: FlowEvent['status']): StepStatus {
  return s === 'ok' || s === 'failed' || s === 'skipped' || s === 'rolled-back' ? s : 'ok';
}

function planSteps(ev: FlowEvent): StepState[] {
  const data = isObj(ev.data) ? ev.data : {};
  return parsePlan(data.plan).map((p) => ({
    ...newStep(p.id),
    title: p.title,
    actor: p.actor,
    target: p.target,
    explain: p.explain,
    ...(p.expect ? { expect: p.expect } : {}),
  }));
}

function newRun(ev: FlowEvent): RunState {
  const data = isObj(ev.data) ? ev.data : {};
  const kind = text(data.kind) ?? 'run';
  const run: RunState = {
    id: ev.run_id,
    flow: ev.flow,
    kind,
    scenario: text(data.scenario),
    title: ev.title ?? kind,
    from: text(data.from),
    to: text(data.to),
    status: 'running',
    startedAt: ev.ts,
    endedAt: null,
    currentStep: null,
    steps: [],
  };
  if (ev.command) run.command = ev.command;
  for (const s of planSteps(ev)) if (!run.steps.some((x) => x.id === s.id)) run.steps.push(s);
  return run;
}

/** A second run.start while the run is open: plan steps not seen yet go in after the current step. */
function mergeStart(run: RunState, ev: FlowEvent): void {
  let at = run.steps.length;
  run.steps.forEach((s, i) => {
    if (s.id === run.currentStep) at = i + 1;
  });
  for (const p of planSteps(ev)) {
    const known = run.steps.find((s) => s.id === p.id);
    if (!known) {
      run.steps.splice(at, 0, p);
      at += 1;
      continue;
    }
    if (known.title === known.id) known.title = p.title;
    if (!known.actor) known.actor = p.actor;
    if (!known.target && p.target) known.target = p.target;
    if (!known.explain && p.explain) known.explain = p.explain;
    if (!known.expect && p.expect) known.expect = p.expect;
  }
}

/** Steps outside the plan go after the last step that has started. */
function stepFor(run: RunState, id: string): StepState {
  const known = run.steps.find((s) => s.id === id);
  if (known) return known;
  const s = newStep(id);
  let at = 0;
  run.steps.forEach((x, i) => {
    if (x.status !== 'pending') at = i + 1;
  });
  run.steps.splice(at, 0, s);
  return s;
}

function latestRunning(run: RunState): string | null {
  let best: StepState | null = null;
  for (const s of run.steps) {
    if (s.status !== 'running') continue;
    if (!best || (s.startedAt ?? '') >= (best.startedAt ?? '')) best = s;
  }
  return best ? best.id : null;
}

function pushNote(list: StepNote[], ev: FlowEvent): void {
  const note: StepNote = { ts: ev.ts, detail: ev.detail ?? '' };
  if (ev.actor) note.actor = ev.actor;
  if (ev.target) note.target = ev.target;
  list.push(note);
  if (list.length > NOTE_LIMIT) list.splice(0, list.length - NOTE_LIMIT);
}

function lastRunStartId(events: readonly FlowEvent[]): string | null {
  for (let i = events.length - 1; i >= 0; i--) if (events[i].type === 'run.start') return events[i].run_id;
  return null;
}

/** The run with this id (default: the last one started) as the bridge would report it. */
export function reduceRun(events: readonly FlowEvent[], runId?: string): RunState | null {
  const id = runId ?? lastRunStartId(events);
  if (!id) return null;
  let run: RunState | null = null;
  for (const ev of events) {
    if (ev.run_id !== id) continue;
    if (ev.type === 'run.start') {
      if (run && run.status === 'running') mergeStart(run, ev);
      else run = newRun(ev);
      continue;
    }
    if (!run) continue;
    switch (ev.type) {
      case 'step.start': {
        if (!ev.step) break;
        const s = stepFor(run, ev.step);
        if (ev.title) s.title = ev.title;
        if (ev.actor) s.actor = ev.actor;
        if (ev.target) s.target = ev.target;
        if (ev.command) s.command = ev.command;
        s.status = 'running';
        s.startedAt = ev.ts;
        s.endedAt = null;
        delete s.detail;
        if (ev.detail) s.detail = ev.detail;
        run.currentStep = s.id;
        if (run.status !== 'running') {
          // A step after run.end: the run was resumed.
          run.status = 'running';
          run.endedAt = null;
        }
        break;
      }
      case 'step.end': {
        if (!ev.step) break;
        const s = stepFor(run, ev.step);
        if (s.title === s.id && ev.title) s.title = ev.title;
        if (ev.actor) s.actor = ev.actor;
        if (ev.target) s.target = ev.target;
        if (ev.command) s.command = ev.command;
        s.status = toEndStatus(ev.status);
        s.endedAt = ev.ts;
        if (ev.detail) s.detail = ev.detail;
        if (run.currentStep === s.id || run.currentStep === null) run.currentStep = latestRunning(run);
        break;
      }
      case 'note': {
        if (!ev.detail) break;
        const target = ev.step ?? run.currentStep;
        if (target) pushNote(stepFor(run, target).notes, ev);
        else pushNote((run.notes ??= []), ev);
        break;
      }
      case 'run.end': {
        const status = toRunStatus(ev.status);
        run.status = status;
        run.endedAt = ev.ts || null;
        run.currentStep = null;
        for (const s of run.steps) {
          if (s.status === 'running') {
            s.status = status;
            s.endedAt = ev.ts;
          } else if (s.status === 'pending') {
            s.status = 'skipped';
            s.endedAt = ev.ts;
          }
        }
        if (ev.detail) pushNote((run.notes ??= []), { ...ev, actor: undefined, target: undefined });
        break;
      }
    }
  }
  return run;
}

function startedMs(r: RunState): number {
  const n = Date.parse(r.startedAt);
  return Number.isFinite(n) ? n : 0;
}

/** Bridge run, with what only the events carry (plan `expect`, explain, command) filled in. */
function fillGaps(bridge: RunState, local: RunState): RunState {
  const byId = new Map(local.steps.map((s) => [s.id, s]));
  return {
    ...bridge,
    command: bridge.command ?? local.command,
    steps: bridge.steps.map((s) => {
      const l = byId.get(s.id);
      if (!l) return s;
      return {
        ...s,
        explain: s.explain ?? l.explain,
        expect: s.expect ?? l.expect,
        command: s.command ?? l.command,
      };
    }),
  };
}

/**
 * Picks the run to show. For the same run the bridge's RunState wins: it holds
 * the bridge's step order, skips and notes. The events only fill fields the
 * bridge does not keep. When they disagree on which run is current, the one
 * that started later wins. A view of a specific flow does not use another
 * flow's run, even if the bridge reported it most recently.
 */
export function chooseRun(stateRun: RunState | null, events: readonly FlowEvent[], flow?: FlowName | null): RunState | null {
  if (flow && stateRun?.flow !== flow) stateRun = null;
  const reduced = reduceRun(flow ? events.filter((event) => event.flow === flow) : events);
  if (!reduced) return stateRun;
  if (!stateRun) return reduced;
  if (stateRun.id === reduced.id) return fillGaps(stateRun, reduced);
  return startedMs(stateRun) > startedMs(reduced) ? stateRun : reduced;
}

/** Step totals: passed, failed (split by whether the plan expected it) and skipped. */
export interface StepTotals {
  total: number;
  passed: number;
  failed: number;
  expectedFailed: number;
  skipped: number;
  rolledBack: number;
  running: number;
  pending: number;
}

export function stepTotals(run: RunState): StepTotals {
  const t: StepTotals = { total: run.steps.length, passed: 0, failed: 0, expectedFailed: 0, skipped: 0, rolledBack: 0, running: 0, pending: 0 };
  for (const s of run.steps) {
    if (s.status === 'ok') t.passed += 1;
    else if (s.status === 'failed') {
      if (s.expect === 'failed') t.expectedFailed += 1;
      else t.failed += 1;
    } else if (s.status === 'skipped') t.skipped += 1;
    else if (s.status === 'rolled-back') t.rolledBack += 1;
    else if (s.status === 'running') t.running += 1;
    else t.pending += 1;
  }
  return t;
}

/** The step that made the run fail: the first failure the plan did not expect. */
export function failedStep(run: RunState): StepState | null {
  return run.steps.find((s) => s.status === 'failed' && s.expect !== 'failed') ?? null;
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

export interface EventsPage {
  events: FlowEvent[];
  /** §7: changes when events.jsonl was replaced or truncated. */
  generation?: number;
  lastSeq?: number;
}

/**
 * Applies a /events response. A different generation means the file was
 * replaced: the bridge then answers with everything it has, and that replaces
 * the buffer.
 */
export function applyEventsPage(
  buffer: readonly FlowEvent[],
  heldGeneration: number | undefined,
  page: EventsPage,
): { events: FlowEvent[]; generation: number | undefined; reset: boolean } {
  if (page.generation !== undefined && heldGeneration !== undefined && page.generation !== heldGeneration) {
    return { events: page.events.slice(-EVENT_BUFFER_LIMIT), generation: page.generation, reset: true };
  }
  const { events, reset } = appendEvents(buffer, page.events);
  return { events, generation: page.generation ?? heldGeneration, reset };
}

export function lastSeq(events: readonly FlowEvent[]): number {
  for (let i = events.length - 1; i >= 0; i--) {
    const s = events[i].seq;
    if (s !== undefined) return s;
  }
  return 0;
}
