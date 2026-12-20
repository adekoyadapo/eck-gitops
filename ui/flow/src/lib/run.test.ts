import { describe, expect, it } from 'vitest';
import type { FlowEvent } from '../contract.ts';
import { appendEvents, applyEventsPage, chooseRun, failedStep, lastSeq, reduceRun, stepTotals } from './run.ts';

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

  it('puts unplanned steps after the last started step, as the bridge does', () => {
    const run = reduceRun([
      start,
      ev({ type: 'step.start', step: 'helm-upgrade' }, 't1'),
      ev({ type: 'step.end', step: 'helm-upgrade', status: 'failed', detail: 'ImagePullBackOff' }, 't2'),
      ev({ type: 'step.start', step: 'helm-rollback', title: 'Roll back', actor: 'helm' }, 't3'),
      ev({ type: 'step.end', step: 'helm-rollback', status: 'ok' }, 't4'),
      ev({ type: 'step.end', step: 'verify', status: 'skipped' }, 't5'),
      ev({ type: 'run.end', status: 'rolled-back' }, 't6'),
    ])!;
    expect(run.steps.map((s) => s.id)).toEqual(['snapshot', 'helm-upgrade', 'helm-rollback', 'verify']);
    expect(run.steps[2]).toMatchObject({ title: 'Roll back', actor: 'helm', status: 'ok' });
    expect(run.steps[3].status).toBe('skipped');
    // Never started and not reported: skipped once the run is over.
    expect(run.steps[0]).toMatchObject({ status: 'skipped', endedAt: 't6' });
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

  it('keeps the run command, run-level notes and the plan expect field', () => {
    const withExpect = ev(
      { type: 'run.start', title: 'Scenario', command: 'make helm-scenario-bad-tag', data: { kind: 'scenario', plan: [...plan, { id: 'images', title: 'Image check finds the missing tag', actor: 'make', expect: 'failed' }] } },
      't0',
    );
    const run = reduceRun([
      withExpect,
      ev({ type: 'note', detail: 'Upgrading es01 from 8.19.5 to 8.19.26 (patch)' }, 't1'),
      ev({ type: 'step.start', step: 'images' }, 't2'),
      ev({ type: 'step.end', step: 'images', status: 'failed', detail: 'Image not found' }, 't3'),
      ev({ type: 'run.end', status: 'failed', detail: 'make x: step verify failed — boom' }, 't4'),
    ])!;
    expect(run.command).toBe('make helm-scenario-bad-tag');
    expect(run.notes?.map((n) => n.detail)).toEqual(['Upgrading es01 from 8.19.5 to 8.19.26 (patch)', 'make x: step verify failed — boom']);
    expect(run.steps.find((s) => s.id === 'images')).toMatchObject({ expect: 'failed', status: 'failed' });
    // An expected failure is not the run's failure.
    expect(failedStep(run)).toBeNull();
  });

  it('merges a second run.start for an open run after the current step', () => {
    const nested = ev({ type: 'run.start', data: { plan: [{ id: 'inner', title: 'Inner', actor: 'make' }, { id: 'verify', title: 'Other title' }] } }, 't2');
    const run = reduceRun([start, ev({ type: 'step.start', step: 'snapshot' }, 't1'), nested])!;
    expect(run.steps.map((s) => s.id)).toEqual(['snapshot', 'inner', 'helm-upgrade', 'verify']);
    expect(run.steps[3].title).toBe('Verify');
    expect(run.steps[0].status).toBe('running');
  });

  it('reopens a finished run when a step starts after run.end', () => {
    const run = reduceRun([start, ev({ type: 'run.end', status: 'failed' }, 't1'), ev({ type: 'step.start', step: 'verify' }, 't2')])!;
    expect(run.status).toBe('running');
    expect(run.currentStep).toBe('verify');
  });

  it('keeps going when the plan is malformed', () => {
    const bad = ev({ type: 'run.start', data: { plan: [{ nope: 1 }, 'x', { id: 'ok-step' }] } }, 't');
    expect(reduceRun([bad])!.steps.map((s) => s.id)).toEqual(['ok-step']);
  });
});

describe('chooseRun', () => {
  it('keeps a failed GitOps preflight out of a live Helm view', () => {
    const gitops = ev({ type: 'run.start', flow: 'gitops', run_id: 'other' }, '2026-12-19T10:01:00Z', 2);
    const failed = ev({ type: 'run.end', flow: 'gitops', run_id: 'other', status: 'failed' }, '2026-12-19T10:01:01Z', 3);
    const latest = reduceRun([gitops, failed]);
    expect(chooseRun(latest, [start, gitops, failed], 'helm')?.id).toBe('r1');
    expect(chooseRun(latest, [gitops, failed], 'helm')).toBeNull();
    expect(chooseRun(latest, [start, gitops, failed])?.id).toBe('other');
  });

  it('falls back to the bridge RunState when events do not cover it', () => {
    const stateRun = reduceRun([start])!;
    expect(chooseRun(stateRun, [])).toBe(stateRun);
  });
  it('keeps the bridge RunState for the same run: its order, statuses and notes win', () => {
    const events = [start, ev({ type: 'step.start', step: 'snapshot', command: 'make helm-upgrade-snapshot' }, 't1')];
    const local = reduceRun(events)!;
    const bridge = {
      ...local,
      currentStep: null,
      status: 'failed' as const,
      steps: [
        { ...local.steps[1], status: 'skipped' as const, explain: undefined },
        { ...local.steps[0], status: 'failed' as const, command: undefined },
      ],
    };
    const shown = chooseRun(bridge, events)!;
    expect(shown.status).toBe('failed');
    expect(shown.steps.map((s) => [s.id, s.status])).toEqual([
      ['helm-upgrade', 'skipped'],
      ['snapshot', 'failed'],
    ]);
    // Only fields the bridge does not hold are filled from the events.
    expect(shown.steps[1].command).toBe('make helm-upgrade-snapshot');
  });
  it('prefers the newer run when they disagree', () => {
    const old = reduceRun([start])!;
    const newer = { ...old, id: 'r9', startedAt: '2026-12-20T00:00:00Z' };
    expect(chooseRun(newer, [start])!.id).toBe('r9');
    expect(chooseRun({ ...old, id: 'r0', startedAt: '2026-12-01T00:00:00Z' }, [start])!.id).toBe('r1');
  });
});

describe('stepTotals', () => {
  it('counts passed, failed and skipped separately', () => {
    const run = reduceRun([
      start,
      ev({ type: 'step.start', step: 'snapshot' }, 't1'),
      ev({ type: 'step.end', step: 'snapshot', status: 'ok' }, 't2'),
      ev({ type: 'step.start', step: 'helm-upgrade' }, 't3'),
      ev({ type: 'step.end', step: 'helm-upgrade', status: 'failed' }, 't4'),
      ev({ type: 'run.end', status: 'failed' }, 't5'),
    ])!;
    expect(stepTotals(run)).toMatchObject({ total: 3, passed: 1, failed: 1, skipped: 1, pending: 0 });
    expect(failedStep(run)?.id).toBe('helm-upgrade');
  });
});

describe('applyEventsPage', () => {
  const a = ev({ type: 'run.start' }, 't1', 1);
  const b = ev({ type: 'step.start', step: 's' }, 't2', 2);
  it('replaces the buffer when the generation changes', () => {
    const fresh = ev({ type: 'run.start', run_id: 'r2' }, 't9', 1);
    const r = applyEventsPage([a, b], 3, { events: [fresh], generation: 4, lastSeq: 1 });
    expect(r).toMatchObject({ reset: true, generation: 4 });
    expect(r.events).toEqual([fresh]);
  });
  it('appends while the generation holds', () => {
    const r = applyEventsPage([a], 3, { events: [b], generation: 3, lastSeq: 2 });
    expect(r).toMatchObject({ reset: false, generation: 3 });
    expect(r.events).toHaveLength(2);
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
