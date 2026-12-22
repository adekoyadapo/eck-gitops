// Checks the UI's reading of data from the real system, copied into fixtures/real/:
//   helm-events.jsonl      helm-path generated/flow/events.jsonl (2026-12-20, up to run 20261220-153004)
//   live-helm-state.json   flow-bridge tools/flow/fixtures/live-helm-state.json
//   live-helm-capture.json flow-bridge tools/flow/replays/live-helm-capture.json
import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import type { FlowEvent, FlowState } from '../src/contract.ts';
import { actorsForFlow } from '../src/lib/actors.ts';
import { defaultRelease, deliveryKind, narrate, nodeProgress, readApp, releaseHistory, replayBadgeInfo } from '../src/lib/derive.ts';
import { deriveEceView } from '../src/lib/ece.ts';
import { conditionTone, waitReasons } from '../src/lib/explain.ts';
import { parseEvent, parseFlowState, parseReplay } from '../src/lib/parse.ts';
import { lastIndexAtOrBefore, snapshotAt, stepMarkers } from '../src/lib/replay.ts';
import { chooseRun, failedStep, reduceRun, stepTotals } from '../src/lib/run.ts';

const FIX = join(dirname(fileURLToPath(import.meta.url)), '..', 'fixtures', 'real');

function realEvents(): FlowEvent[] {
  return readFileSync(join(FIX, 'helm-events.jsonl'), 'utf8')
    .split('\n')
    .filter((l) => l.trim())
    .map((l) => parseEvent(JSON.parse(l)))
    .filter((e): e is FlowEvent => e !== null);
}

function fixtureState(): FlowState {
  const s = parseFlowState(JSON.parse(readFileSync(join(FIX, 'live-helm-state.json'), 'utf8')));
  if (!s) throw new Error('fixture is not a FlowState');
  return s;
}

describe('real Helm path events', () => {
  const events = realEvents();

  it('the failed patch run: the wait step is the failure, 6 passed, 1 failed, 5 skipped', () => {
    const run = reduceRun(events, '20261220-135648')!;
    expect(run).toMatchObject({ status: 'failed', kind: 'patch', from: '8.19.5', to: '8.19.26', command: 'make helm-patch' });
    expect(stepTotals(run)).toMatchObject({ total: 12, passed: 6, failed: 1, skipped: 5, running: 0, pending: 0 });
    expect(failedStep(run)?.id).toBe('roll-elasticsearch');
    expect(run.steps.map((s) => s.id)).toEqual([
      'resolve', 'images', 'preflight', 'traffic', 'snapshot', 'helm-upgrade',
      'roll-elasticsearch', 'roll-kibana', 'verify', 'traffic-report', 'traffic-restore', 'history',
    ]);
    // The run-level failure detail is kept as a run note.
    expect(run.notes?.at(-1)?.detail).toContain('step roll-elasticsearch failed');
  });

  it('the failed patch run reads as a failed wait step, with no rollback suggested', () => {
    const run = reduceRun(events, '20261220-135648')!;
    const n = narrate(fixtureState(), run, 'replay');
    expect(n.tone).toBe('bad');
    expect(n.text).toMatch(/^Failed at "Operator rolls Elasticsearch to 8\.19\.26": Elasticsearch es01 green: 6 nodes on 8\.19\.26/);
    expect(n.text).not.toMatch(/roll ?back|restore/i);
  });

  it('the major run: the elected master went down twice and Kibana was ready before master-0 rejoined', () => {
    const run = reduceRun(events, '20261220-141134')!;
    expect(run.status).toBe('ok');
    const notes = run.steps.flatMap((s) => s.notes);
    const elected = notes.filter((n) => n.detail.includes('the elected master')).map((n) => n.detail.split(' ')[0]);
    expect(elected).toEqual(['es01-es-master-1', 'es01-es-master-0']);
    const kbReady = notes.find((n) => /kb01.*(ready|available).*9\.4\.10/i.test(n.detail) || /Kibana.*9\.4\.10/.test(n.detail));
    const m0Back = notes.find((n) => n.detail.startsWith('es01-es-master-0') && /joined|rejoined/.test(n.detail));
    expect(kbReady && m0Back).toBeTruthy();
    expect(Date.parse(kbReady!.ts)).toBeLessThan(Date.parse(m0Back!.ts));
  });

  it('a refused helm rollback is the failure, and the rest is skipped', () => {
    const run = reduceRun(events, '20261220-142539')!;
    expect(failedStep(run)?.id).toBe('rollback-check');
    expect(stepTotals(run)).toMatchObject({ passed: 0, failed: 1, skipped: 5 });
  });

  it('bad-tag: the expected failures are not the run failure', () => {
    const run = reduceRun(events, '20261220-142547')!;
    expect(run.steps.find((s) => s.id === 'images')).toMatchObject({ status: 'failed', expect: 'failed' });
    expect(run.steps.find((s) => s.id === 'roll-elasticsearch')).toMatchObject({ status: 'failed', expect: 'failed' });
    expect(failedStep(run)?.id).toBe('helm-rollback');
    expect(stepTotals(run)).toMatchObject({ expectedFailed: 2, failed: 1 });
  });

  it('keeps each run its own titles when two runs reuse step ids', () => {
    const t0 = Date.parse(events[0].ts);
    const replayEvents = events.map((e) => ({ ...e, t: Date.parse(e.ts) - t0 }));
    const markers = stepMarkers({ v: 1, meta: { id: 'x', title: 'x', flow: 'helm', kind: 'x', source: 'recorded', recordedAt: events[0].ts, durationMs: 1, outcome: 'ok' }, frames: [], events: replayEvents });
    const titles = markers.filter((m) => m.step === 'helm-upgrade' && m.kind === 'start').map((m) => m.title);
    expect(titles).toContain('helm upgrade eck-stack to 8.19.26');
    expect(titles).toContain('helm upgrade eck-stack with an image that does not exist');
  });
});

describe('bridge fixture (idle Helm cluster)', () => {
  const s = fixtureState();

  it('reads an empty upgrade queue as no wait reported', () => {
    expect(s.elasticsearch[0].upgradeInProgress).toEqual([]);
    expect(waitReasons(s, null)).toEqual([]);
  });

  it('shows ResourcesAwareManagement=False as benign', () => {
    const ram = s.elasticsearch[0].conditions.find((c) => c.type === 'ResourcesAwareManagement')!;
    expect(ram.status).toBe('False');
    expect(conditionTone(ram.type, ram.status)).toBe('neutral');
  });

  it('counts nodes against spec while idle and gives no rate from one reading', () => {
    expect(nodeProgress(s.elasticsearch[0], null)).toMatchObject({ done: 6, total: 6, version: '8.19.5' });
    expect(readApp(s.app).rate).toBeNull();
  });

  it('shows the selected release history, not the last rows of every release', () => {
    expect(defaultRelease(s.helm)).toBe('eck-stack');
    const h = releaseHistory(s.helm, 'eck-stack');
    expect(h.length).toBeGreaterThan(0);
    expect(h.every((x) => x.release === 'eck-stack')).toBe(true);
    // The old view (last six rows of all releases) did not show eck-stack at all.
    expect(s.helm!.history.slice(-6).some((x) => x.release === 'eck-stack')).toBe(false);
  });

  it('keeps Helm off the GitOps route even though a Helm release exists there', () => {
    expect(deliveryKind({ flow: 'helm', state: s })).toBe('helm');
    expect(deliveryKind({ flow: 'gitops', state: { ...s, argocd: null } })).toBeNull();
  });
});

describe('recorded bridge capture', () => {
  const replay = parseReplay(JSON.parse(readFileSync(join(FIX, 'live-helm-capture.json'), 'utf8')))!;

  it('uses the bridge RunState for the same run, never the local reducer', () => {
    let compared = 0;
    for (const f of replay.frames) {
      if (!f.state.run) continue;
      const events = replay.events.slice(0, lastIndexAtOrBefore(replay.events, f.t) + 1);
      const shown = chooseRun(f.state.run, events);
      if (shown?.id !== f.state.run.id) continue;
      compared += 1;
      expect(shown.steps.map((s) => [s.id, s.status])).toEqual(f.state.run.steps.map((s) => [s.id, s.status]));
      expect(shown.status).toBe(f.state.run.status);
    }
    expect(compared).toBeGreaterThan(10);
  });
});

describe('synthetic ECE bridge replays', () => {
  const replaysDir = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..', 'tools', 'flow', 'replays');

  it('parses and derives synthetic-ece-3zone-major and synthetic-ece-failed-rollback with Synthetic replay provenance and no make actor', () => {
    for (const file of ['synthetic-ece-3zone-major.json', 'synthetic-ece-failed-rollback.json']) {
      const full = join(replaysDir, file);
      expect(existsSync(full), `missing ${file}`).toBe(true);
      const r = parseReplay(JSON.parse(readFileSync(full, 'utf8')));
      expect(r, file).not.toBeNull();
      expect(r!.meta.flow).toBe('ece');
      expect(r!.meta.source).toBe('synthetic');
      expect(r!.meta.origin).toBe('synthetic (fake ECE)');
      const badge = replayBadgeInfo(r!.meta);
      expect(badge.main).toBe('Synthetic replay');
      expect(badge.sub).toContain('fake ECE');
      expect(badge.main).not.toContain('Recorded');
      for (const frame of r!.frames) {
        const snap = snapshotAt(r!, frame.t);
        const derived = deriveEceView(snap.state, snap.run, snap.now);
        expect(derived.zoneCount).toBeGreaterThanOrEqual(1);
        expect(derived.zoneCount).toBeLessThanOrEqual(3);
        expect(actorsForFlow(snap.run, snap.state, 'ece', 'ece')).not.toContain('make');
      }
      if (file === 'synthetic-ece-failed-rollback.json') {
        const endSnap = snapshotAt(r!, r!.meta.durationMs);
        const endDerived = deriveEceView(endSnap.state, endSnap.run, endSnap.now);
        expect(endDerived.failedPlan).not.toBeNull();
        expect(endDerived.failedPlan?.stayedOnPreviousVersion).toBe(true);
      }
    }
  });
});
