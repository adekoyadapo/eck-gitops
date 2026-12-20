// Invariants every shipped replay must satisfy (used by gen-replays and the tests).
import type { FlowEvent, Replay, ReplayEvent } from '../../src/contract.ts';
import { parsePlan } from '../../src/lib/parse.ts';
import { realRun } from './real.ts';

const TERMINAL = new Set(['ok', 'failed', 'skipped', 'rolled-back']);

/** Consecutive events of one run each. */
export function runsOf(events: readonly ReplayEvent[]): ReplayEvent[][] {
  const runs: ReplayEvent[][] = [];
  for (const e of events) {
    const cur = runs.at(-1);
    if (cur && cur[0].run_id === e.run_id) cur.push(e);
    else runs.push([e]);
  }
  return runs;
}

function checkRun(events: readonly ReplayEvent[], p: string[]): void {
  const start = events[0];
  const id = start.run_id;
  if (start.type !== 'run.start') {
    p.push(`run ${id}: first event must be run.start`);
    return;
  }
  const plan = parsePlan(start.data?.plan);
  if (plan.length === 0) p.push(`run ${id}: run.start has no plan`);
  const planned = new Set(plan.map((s) => s.id));
  if (events.at(-1)?.type !== 'run.end') p.push(`run ${id}: last event must be run.end`);
  let sawFailure = false;
  const ended = new Set<string>();
  for (const e of events) {
    if ((e.type === 'step.start' || e.type === 'step.end') && e.step && !planned.has(e.step) && !sawFailure) {
      p.push(`run ${id}: unplanned step ${e.step} before any failure`);
    }
    if (e.type === 'step.end' && e.step) {
      if (!TERMINAL.has(e.status ?? 'ok')) p.push(`run ${id}: step.end ${e.step} has non-terminal status ${e.status}`);
      if (e.status === 'failed') sawFailure = true;
      ended.add(e.step);
    }
  }
  for (const s of planned) if (!ended.has(s)) p.push(`run ${id}: planned step ${s} never ends`);
}

function sameEvent(a: FlowEvent, b: FlowEvent): boolean {
  const strip = (e: FlowEvent) => {
    const { seq: _seq, t: _t, ...rest } = e as FlowEvent & { t?: number };
    void _seq;
    void _t;
    return JSON.stringify(rest);
  };
  return strip(a) === strip(b);
}

export function checkReplay(r: Replay): string[] {
  const p: string[] = [];
  if (r.v !== 1) p.push('v must be 1');
  if (!r.meta.id) p.push('meta.id missing');
  if (r.frames.length === 0) p.push('no frames');
  if (r.frames[0]?.t !== 0) p.push('first frame must be at t=0');
  for (let i = 1; i < r.frames.length; i++) if (r.frames[i].t < r.frames[i - 1].t) p.push(`frame ${i} out of order`);
  for (let i = 1; i < r.events.length; i++) if (r.events[i].t < r.events[i - 1].t) p.push(`event ${i} out of order`);
  const last = Math.max(r.frames.at(-1)?.t ?? 0, r.events.at(-1)?.t ?? 0);
  if (r.meta.durationMs < last) p.push('durationMs shorter than the content');
  if (r.events.length === 0) return [...p, 'no events'];

  const runs = runsOf(r.events);
  const ids = runs.map((x) => x[0].run_id);
  if (new Set(ids).size !== ids.length) p.push('a run is split into separate stretches');
  for (const run of runs) checkRun(run, p);
  const end = r.events.at(-1)!;
  if (end.type === 'run.end' && (end.status ?? 'ok') !== r.meta.outcome) p.push(`meta.outcome ${r.meta.outcome} does not match run.end ${end.status}`);
  for (const e of r.events) {
    if (e.flow !== r.meta.flow) {
      p.push(`event flow ${e.flow} != ${r.meta.flow}`);
      break;
    }
  }
  for (const f of r.frames) {
    if (f.state.flow !== r.meta.flow) {
      p.push(`frame at ${f.t} has flow ${f.state.flow}`);
      break;
    }
  }

  // A replay that names a recorded run must carry that run's events unchanged.
  if (r.meta.basedOn) {
    if (runs.length !== 1 || ids[0] !== r.meta.basedOn) p.push(`basedOn ${r.meta.basedOn} but the events are from ${ids.join(', ')}`);
    else {
      const real = realRun(r.meta.basedOn);
      if (real.length !== r.events.length || real.some((e, i) => !sameEvent(e, r.events[i]))) p.push(`events differ from recorded run ${r.meta.basedOn}`);
    }
  }
  // "recorded" means nothing was simulated: no cluster in any frame.
  if (r.meta.source === 'recorded') {
    if (!r.meta.basedOn) p.push('a recorded replay must name its run (basedOn)');
    if (r.frames.some((f) => f.state.elasticsearch.length || f.state.kibana || f.state.helm || f.state.app)) p.push('a recorded replay must not carry simulated cluster state');
  }
  return p;
}
