import { describe, expect, it } from 'vitest';
import type { FlowEvent } from '../contract.ts';
import { appendEvents, chooseRun, lastSeq, reduceRun } from './run.ts';

const base = { v: 1 as const, flow: 'helm' as const, run_id: 'r1' };
const plan = [
  { id: 'snapshot', title: 'Take snapshot', actor: 'elasticsearch', target: 'es01' },
  { id: 'helm-upgrade', title: 'Upgrade release', actor: 'helm' },
  { id: 'verify', title: 'Verify', actor: 'make' },
];

function ev(partial: Partial<FlowEvent> & Pick<FlowEvent, 'type'>, ts: string, seq?: number): FlowEvent {
  return { ...base, ts, ...(seq !== undefined ? { seq } : {}), ...partial };
}

const start = ev({ type: 'run.start', title: 'Upgrade', data: { kind: 'patch', from: '8.19.5', to: '8.19.26', plan } }, '2026-12-19T10:00:00Z', 1);

describe('reduceRun', () => {
  it('draws the whole plan before anything runs', () => {
    const run = reduceRun([start])!;
    expect(run.steps.map((s) => s.id)).toEqual(['snapshot', 'helm-upgrade', 'verify']);
    expect(run.steps.every((s) => s.status === 'pending')).toBe(true);
    expect(run).toMatchObject({ kind: 'patch', from: '8.19.5', to: '8.19.26', status: 'running', currentStep: null });
  });

  it('tracks step status, command, detail and notes', () => {
    const run = reduceRun([
      start,
      ev({ type: 'step.start', step: 'snapshot', command: 'make helm-snapshot' }, '2026-12-19T10:00:05Z'),
      ev({ type: 'note', step: 'snapshot', detail: 'started', actor: 'elasticsearch' }, '2026-12-19T10:00:06Z'),
      ev({ type: 'step.end', step: 'snapshot', status: 'ok', detail: 'SUCCESS' }, '2026-12-19T10:00:20Z'),
      ev({ type: 'step.start', step: 'helm-upgrade' }, '2026-12-19T10:00:21Z'),
    ])!;
    const snap = run.steps[0];
    expect(snap).toMatchObject({ status: 'ok', command: 'make helm-snapshot', detail: 'SUCCESS', startedAt: '2026-12-19T10:00:05Z', endedAt: '2026-12-19T10:00:20Z' });
    expect(snap.notes).toHaveLength(1);
    expect(run.currentStep).toBe('helm-upgrade');
  });

  it('appends unplanned rollback steps after the plan, in arrival order', () => {
    const run = reduceRun([
      start,
      ev({ type: 'step.start', step: 'helm-upgrade' }, 't1'),
      ev({ type: 'step.end', step: 'helm-upgrade', status: 'failed', detail: 'ImagePullBackOff' }, 't2'),
      ev({ type: 'step.start', step: 'helm-rollback', title: 'Roll back', actor: 'helm' }, 't3'),
      ev({ type: 'step.end', step: 'helm-rollback', status: 'ok' }, 't4'),
      ev({ type: 'step.end', step: 'verify', status: 'skipped' }, 't5'),
      ev({ type: 'run.end', status: 'rolled-back' }, 't6'),
    ])!;
    expect(run.steps.map((s) => s.id)).toEqual(['snapshot', 'helm-upgrade', 'verify', 'helm-rollback']);
    expect(run.steps[3]).toMatchObject({ title: 'Roll back', actor: 'helm', status: 'ok' });
    expect(run.steps[2].status).toBe('skipped');
    expect(run.status).toBe('rolled-back');
    expect(run.endedAt).toBe('t6');
    expect(run.currentStep).toBeNull();
  });

  it('uses the latest run when several are in the file and ignores other run ids', () => {
    const second = { ...start, run_id: 'r2', ts: '2026-12-19T11:00:00Z', title: 'Second' };
    const run = reduceRun([start, second, ev({ type: 'step.start', step: 'snapshot' }, 'x'), { ...ev({ type: 'step.start', step: 'snapshot' }, 'y'), run_id: 'r2' }])!;
    expect(run.id).toBe('r2');
    expect(run.steps[0].startedAt).toBe('y');
  });

  it('returns null without a run.start (file truncated)', () => {
    expect(reduceRun([ev({ type: 'step.start', step: 'x' }, 't')])).toBeNull();
  });

  it('keeps going when the plan is malformed', () => {
    const bad = ev({ type: 'run.start', data: { plan: [{ nope: 1 }, 'x', { id: 'ok-step' }] } }, 't');
    expect(reduceRun([bad])!.steps.map((s) => s.id)).toEqual(['ok-step']);
  });
});

describe('chooseRun', () => {
  it('falls back to the bridge RunState when events do not cover it', () => {
    const stateRun = reduceRun([start])!;
    expect(chooseRun(stateRun, [])).toBe(stateRun);
  });
  it('prefers the newer run when they disagree', () => {
    const old = reduceRun([start])!;
    const newer = { ...old, id: 'r9', startedAt: '2026-12-20T00:00:00Z' };
    expect(chooseRun(newer, [start])!.id).toBe('r9');
    expect(chooseRun({ ...old, id: 'r0', startedAt: '2026-12-01T00:00:00Z' }, [start])!.id).toBe('r1');
  });
});

describe('appendEvents', () => {
  const a = ev({ type: 'run.start' }, 't1', 1);
  const b = ev({ type: 'step.start', step: 's' }, 't2', 2);
  it('appends new events and skips duplicates', () => {
    const r1 = appendEvents([a], [a, b]);
    expect(r1.events).toHaveLength(2);
    expect(r1.reset).toBe(false);
    expect(lastSeq(r1.events)).toBe(2);
  });
  it('resets when seq restarts with different content (events.jsonl truncated)', () => {
    const fresh = ev({ type: 'run.start', run_id: 'r2' }, 't9', 1);
    const r = appendEvents([a, b], [fresh]);
    expect(r.reset).toBe(true);
    expect(r.events).toEqual([fresh]);
  });
});
