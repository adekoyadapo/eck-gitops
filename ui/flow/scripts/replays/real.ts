// Runs recorded by the Helm path (helm-path generated/flow/events.jsonl, copied
// to fixtures/real/helm-events.jsonl). Illustrative replays reuse their events
// word for word; only the cluster state around them is simulated.
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { FlowEvent, PlanStep } from '../../src/contract.ts';
import { parseEvent, parsePlan } from '../../src/lib/parse.ts';

export const REAL_EVENTS_FILE = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'fixtures', 'real', 'helm-events.jsonl');

let cache: FlowEvent[] | null = null;

export function realEvents(): FlowEvent[] {
  cache ??= readFileSync(REAL_EVENTS_FILE, 'utf8')
    .split('\n')
    .filter((l) => l.trim())
    .map((l) => parseEvent(JSON.parse(l)))
    .filter((e): e is FlowEvent => e !== null);
  return cache;
}

/** Every event of one run, in file order. Throws if the run is missing or has not ended. */
export function realRun(runId: string): FlowEvent[] {
  const events = realEvents().filter((e) => e.run_id === runId);
  if (!events.length) throw new Error(`run ${runId} is not in ${REAL_EVENTS_FILE}`);
  if (events.at(-1)?.type !== 'run.end') throw new Error(`run ${runId} has not ended in ${REAL_EVENTS_FILE}`);
  return events;
}

/** The plan a run declared, step by step. */
export function realPlan(runId: string): PlanStep[] {
  const start = realRun(runId).find((e) => e.type === 'run.start');
  return parsePlan(start?.data?.plan);
}

/** One plan step from a recorded run, for synthetic runs that use the same catalogue entry. */
export function realPlanStep(runId: string, id: string, as = id): PlanStep {
  const step = realPlan(runId).find((s) => s.id === id);
  if (!step) throw new Error(`run ${runId} has no plan step ${id}`);
  return { ...step, id: as };
}

/** The last event before `runId` started whose detail matches, e.g. the previous snapshot. */
export function lastEventBefore(runId: string, pattern: RegExp): { event: FlowEvent; match: RegExpMatchArray } | null {
  const all = realEvents();
  const first = all.findIndex((e) => e.run_id === runId);
  for (let i = first - 1; i >= 0; i--) {
    const match = all[i].detail?.match(pattern);
    if (match) return { event: all[i], match };
  }
  return null;
}
