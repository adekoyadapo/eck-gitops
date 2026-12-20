// Invariants every shipped replay must satisfy (used by gen-replays and the tests).
import type { Replay } from '../../src/contract.ts';
import { parsePlan } from '../../src/lib/parse.ts';

const TERMINAL = new Set(['ok', 'failed', 'skipped', 'rolled-back']);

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

  const start = r.events[0];
  if (start?.type !== 'run.start') return [...p, 'first event must be run.start'];
  const plan = parsePlan(start.data?.plan);
  if (plan.length === 0) p.push('run.start has no plan');
  const planned = new Set(plan.map((s) => s.id));
  const end = r.events.at(-1);
  if (end?.type !== 'run.end') p.push('last event must be run.end');
  else if ((end.status ?? 'ok') !== r.meta.outcome) p.push(`meta.outcome ${r.meta.outcome} does not match run.end ${end.status}`);

  let sawFailure = false;
  const ended = new Set<string>();
  for (const e of r.events) {
    if (e.flow !== r.meta.flow) p.push(`event flow ${e.flow} != ${r.meta.flow}`);
    if (e.run_id !== start.run_id) p.push(`event run_id ${e.run_id} != ${start.run_id}`);
    if ((e.type === 'step.start' || e.type === 'step.end') && e.step && !planned.has(e.step) && !sawFailure) {
      p.push(`unplanned step ${e.step} before any failure`);
    }
    if (e.type === 'step.end' && e.step) {
      if (!TERMINAL.has(e.status ?? 'ok')) p.push(`step.end ${e.step} has non-terminal status ${e.status}`);
      if (e.status === 'failed') sawFailure = true;
      ended.add(e.step);
    }
  }
  for (const id of planned) if (!ended.has(id)) p.push(`planned step ${id} never ends`);
  if (r.meta.source !== 'illustrative') p.push('illustrative replays must say source: "illustrative"');
  for (const f of r.frames) {
    if (f.state.flow !== r.meta.flow) {
      p.push(`frame at ${f.t} has flow ${f.state.flow}`);
      break;
    }
  }
  return p;
}
