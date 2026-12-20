import { describe, expect, it } from 'vitest';
import type { Replay, ReplayMeta } from '../contract.ts';
import { emptyState } from './parse.ts';
import { advance, clampTime, lastIndexAtOrBefore, mergeReplays, nextMarkerTime, prevMarkerTime, replayEpoch, snapshotAt, stepMarkers } from './replay.ts';

function state(tag: string) {
  const s = emptyState();
  s.generatedAt = tag;
  return s;
}

const replay: Replay = {
  v: 1,
  meta: { id: 'r', title: 'R', flow: 'helm', kind: 'patch', source: 'illustrative', recordedAt: '2026-12-19T10:00:00Z', durationMs: 10_000, outcome: 'rolled-back' },
  frames: [
    { t: 0, state: state('2026-12-19T10:00:00Z') },
    { t: 4000, state: state('2026-12-19T10:00:04Z') },
    { t: 8000, state: state('2026-12-19T10:00:08Z') },
  ],
  events: [
    { v: 1, t: 0, ts: '2026-12-19T10:00:00Z', flow: 'helm', run_id: 'x', type: 'run.start', data: { kind: 'patch', plan: [{ id: 'a', title: 'Step A', actor: 'make' }, { id: 'b', title: 'Step B', actor: 'helm' }] } },
    { v: 1, t: 1000, ts: '2026-12-19T10:00:01Z', flow: 'helm', run_id: 'x', type: 'step.start', step: 'a' },
    { v: 1, t: 3000, ts: '2026-12-19T10:00:03Z', flow: 'helm', run_id: 'x', type: 'step.end', step: 'a', status: 'ok' },
    { v: 1, t: 5000, ts: '2026-12-19T10:00:05Z', flow: 'helm', run_id: 'x', type: 'step.start', step: 'b' },
    { v: 1, t: 6000, ts: '2026-12-19T10:00:06Z', flow: 'helm', run_id: 'x', type: 'step.end', step: 'b', status: 'failed' },
    { v: 1, t: 9000, ts: '2026-12-19T10:00:09Z', flow: 'helm', run_id: 'x', type: 'run.end', status: 'rolled-back' },
  ],
};

describe('replay engine', () => {
  it('finds the frame in effect at any time', () => {
    expect(lastIndexAtOrBefore(replay.frames, -5)).toBe(-1);
    expect(lastIndexAtOrBefore(replay.frames, 0)).toBe(0);
    expect(lastIndexAtOrBefore(replay.frames, 3999)).toBe(0);
    expect(lastIndexAtOrBefore(replay.frames, 4000)).toBe(1);
    expect(lastIndexAtOrBefore(replay.frames, 99_999)).toBe(2);
  });

  it('builds the run from the events up to t', () => {
    const at2 = snapshotAt(replay, 2000);
    expect(at2.frameIndex).toBe(0);
    expect(at2.run!.steps.map((s) => s.status)).toEqual(['running', 'pending']);
    const at7 = snapshotAt(replay, 7000);
    expect(at7.frameIndex).toBe(1);
    expect(at7.run!.steps.map((s) => s.status)).toEqual(['ok', 'failed']);
    expect(at7.run!.status).toBe('running');
    expect(snapshotAt(replay, 10_000).run!.status).toBe('rolled-back');
  });

  it('scrubbing backwards gives the same answer as playing forwards', () => {
    const forward = snapshotAt(replay, 5500);
    snapshotAt(replay, 9500);
    expect(snapshotAt(replay, 5500)).toEqual(forward);
  });

  it('clamps time and maps it to wall clock', () => {
    expect(clampTime(replay, -1)).toBe(0);
    expect(clampTime(replay, 1e9)).toBe(10_000);
    expect(clampTime(replay, Number.NaN)).toBe(0);
    expect(replayEpoch(replay)).toBe(Date.parse('2026-12-19T10:00:00Z'));
    expect(snapshotAt(replay, 4000).now).toBe(Date.parse('2026-12-19T10:00:04Z'));
  });

  it('produces step markers with titles from the plan, failures and the end', () => {
    const m = stepMarkers(replay);
    expect(m.map((x) => [x.t, x.kind, x.title])).toEqual([
      [1000, 'start', 'Step A'],
      [5000, 'start', 'Step B'],
      [6000, 'failed', 'Step B'],
      [9000, 'end', 'Run finished'],
    ]);
    expect(nextMarkerTime(m, 0)).toBe(1000);
    expect(nextMarkerTime(m, 1000)).toBe(5000);
    expect(nextMarkerTime(m, 5000)).toBeNull();
    expect(prevMarkerTime(m, 5200)).toBe(1000);
    expect(prevMarkerTime(m, 7000)).toBe(5000);
    expect(prevMarkerTime(m, 500)).toBeNull();
  });

  it('advances by speed and stops at the end', () => {
    expect(advance(1000, 100, 8, 10_000)).toEqual({ t: 1800, ended: false });
    expect(advance(9900, 100, 8, 10_000)).toEqual({ t: 10_000, ended: true });
    expect(advance(1000, -50, 8, 10_000)).toEqual({ t: 1000, ended: false });
  });
});

describe('replay list', () => {
  const meta = (id: string, source: ReplayMeta['source'], recordedAt = '2026-12-20T00:00:00Z'): ReplayMeta => ({
    id,
    title: id,
    flow: 'helm',
    kind: 'upgrade',
    source,
    recordedAt,
    durationMs: 1000,
    outcome: 'ok',
  });

  it('keeps the bundled order when there is no bridge', () => {
    const bundled = [meta('a', 'illustrative'), meta('b', 'illustrative'), meta('real', 'recorded')];
    expect(mergeReplays(bundled, []).map((m) => m.id)).toEqual(['a', 'b', 'real']);
  });

  it('puts the bridge recordings first, newest first, and lets them replace a bundled copy', () => {
    const bundled = [meta('a', 'illustrative'), meta('real', 'recorded')];
    const bridge = [meta('old', 'recorded', '2026-12-19T00:00:00Z'), meta('real', 'recorded', '2026-12-20T10:00:00Z'), meta('a', 'illustrative')];
    const out = mergeReplays(bundled, bridge);
    expect(out.map((m) => m.id)).toEqual(['real', 'old', 'a']);
    expect(out[0].recordedAt).toBe('2026-12-20T10:00:00Z');
    expect(out.find((m) => m.id === 'a')).toBe(bundled[0]);
  });
});
