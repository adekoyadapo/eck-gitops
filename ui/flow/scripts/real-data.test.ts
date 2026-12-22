// Validates replays in tools/flow/replays/*.json (synthetic demos shipped in
// the repo plus any newly recorded replays captured locally via make flow-record
// or make flow-record-ece), and checks synthetic Helm/reducer state edge cases.
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import type { FlowEvent, FlowState } from '../src/contract.ts';
import { actorsForFlow } from '../src/lib/actors.ts';
import { defaultRelease, deliveryKind, narrate, nodeProgress, readApp, releaseHistory, replayBadgeInfo } from '../src/lib/derive.ts';
import { deriveEceView } from '../src/lib/ece.ts';
import { conditionTone, waitReasons } from '../src/lib/explain.ts';
import { KNOWN_FLOWS, parseFlowState, parseReplay } from '../src/lib/parse.ts';
import { lastIndexAtOrBefore, snapshotAt, stepMarkers } from '../src/lib/replay.ts';
import { chooseRun, failedStep, reduceRun, stepTotals } from '../src/lib/run.ts';
import { helmInitial } from './replays/topologies.ts';

const REPLAYS_DIR = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..', 'tools', 'flow', 'replays');
const ALL_REPLAY_FILES = existsSync(REPLAYS_DIR)
  ? readdirSync(REPLAYS_DIR).filter((f) => f.endsWith('.json') && f !== 'manifest.json').sort()
  : [];
const RECORDED_REPLAY_FILES = ALL_REPLAY_FILES.filter((f) => {
  try {
    const r = parseReplay(JSON.parse(readFileSync(join(REPLAYS_DIR, f), 'utf8')));
    return r?.meta.source === 'recorded';
  } catch {
    return false;
  }
});

describe('synthetic Helm cluster state', () => {
  const s: FlowState = parseFlowState(
    JSON.parse(
      JSON.stringify(
        helmInitial({
          version: '8.19.5',
          at: '2026-12-20T19:00:00Z',
          eckStackRevision: 3,
        }),
      ),
    ),
  );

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
    expect(s.helm!.history.slice(-6).some((x) => x.release === 'eck-stack')).toBe(false);
  });

  it('keeps Helm off the GitOps route even though a Helm release exists there', () => {
    expect(deliveryKind({ flow: 'helm', state: s })).toBe('helm');
    expect(deliveryKind({ flow: 'gitops', state: { ...s, argocd: null } })).toBeNull();
  });

  it('distinguishes expected-failed scenario steps from actual failures and keeps per-run step titles', () => {
    const events: FlowEvent[] = [
      {
        v: 1,
        ts: '2026-12-20T20:00:00Z',
        flow: 'helm',
        run_id: 'syn-patch',
        type: 'run.start',
        command: 'make helm-patch',
        data: {
          kind: 'patch',
          from: '8.19.5',
          to: '8.19.26',
          plan: [
            { id: 'helm-upgrade', title: 'helm upgrade eck-stack to 8.19.26', actor: 'helm' },
            { id: 'roll-elasticsearch', title: 'Operator rolls Elasticsearch to 8.19.26', actor: 'eck-operator' },
            { id: 'verify', title: 'Verify the upgrade', actor: 'make' },
          ],
        },
      },
      { v: 1, ts: '2026-12-20T20:00:02Z', flow: 'helm', run_id: 'syn-patch', type: 'step.start', step: 'helm-upgrade' },
      { v: 1, ts: '2026-12-20T20:00:05Z', flow: 'helm', run_id: 'syn-patch', type: 'step.end', step: 'helm-upgrade', status: 'ok' },
      { v: 1, ts: '2026-12-20T20:00:06Z', flow: 'helm', run_id: 'syn-patch', type: 'step.start', step: 'roll-elasticsearch' },
      { v: 1, ts: '2026-12-20T20:02:00Z', flow: 'helm', run_id: 'syn-patch', type: 'step.end', step: 'roll-elasticsearch', status: 'failed', detail: 'wait timed out' },
      { v: 1, ts: '2026-12-20T20:02:00Z', flow: 'helm', run_id: 'syn-patch', type: 'step.end', step: 'verify', status: 'skipped' },
      { v: 1, ts: '2026-12-20T20:02:00Z', flow: 'helm', run_id: 'syn-patch', type: 'run.end', status: 'failed', detail: 'step roll-elasticsearch failed' },
      {
        v: 1,
        ts: '2026-12-20T20:10:00Z',
        flow: 'helm',
        run_id: 'syn-bad-tag',
        type: 'run.start',
        command: 'make helm-scenario-bad-tag',
        data: {
          kind: 'scenario',
          scenario: 'bad-tag',
          from: '8.19.5',
          to: '8.19.26',
          plan: [
            { id: 'images', title: 'Image check catches missing tag', actor: 'make', expect: 'failed' },
            { id: 'helm-upgrade', title: 'helm upgrade eck-stack with an image that does not exist', actor: 'helm' },
            { id: 'helm-rollback', title: 'helm rollback eck-stack', actor: 'helm' },
          ],
        },
      },
      { v: 1, ts: '2026-12-20T20:10:01Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'step.start', step: 'images' },
      { v: 1, ts: '2026-12-20T20:10:02Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'step.end', step: 'images', status: 'failed' },
      { v: 1, ts: '2026-12-20T20:10:03Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'step.start', step: 'helm-upgrade' },
      { v: 1, ts: '2026-12-20T20:10:05Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'step.end', step: 'helm-upgrade', status: 'ok' },
      { v: 1, ts: '2026-12-20T20:10:06Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'step.start', step: 'helm-rollback' },
      { v: 1, ts: '2026-12-20T20:10:10Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'step.end', step: 'helm-rollback', status: 'failed' },
      { v: 1, ts: '2026-12-20T20:10:10Z', flow: 'helm', run_id: 'syn-bad-tag', type: 'run.end', status: 'failed' },
    ];

    const failedPatch = reduceRun(events, 'syn-patch')!;
    expect(failedStep(failedPatch)?.id).toBe('roll-elasticsearch');
    expect(stepTotals(failedPatch)).toMatchObject({ total: 3, passed: 1, failed: 1, skipped: 1 });
    const n = narrate(s, failedPatch, 'replay');
    expect(n.tone).toBe('bad');
    expect(n.text).not.toMatch(/roll ?back|restore/i);

    const badTag = reduceRun(events, 'syn-bad-tag')!;
    expect(failedStep(badTag)?.id).toBe('helm-rollback');
    expect(stepTotals(badTag)).toMatchObject({ expectedFailed: 1, failed: 1 });

    const t0 = Date.parse(events[0].ts);
    const replayEvents = events.map((e) => ({ ...e, t: Date.parse(e.ts) - t0 }));
    const markers = stepMarkers({
      v: 1,
      meta: { id: 'x', title: 'x', flow: 'helm', kind: 'x', source: 'synthetic', recordedAt: events[0].ts, durationMs: 700_000, outcome: 'ok' },
      frames: [],
      events: replayEvents,
    });
    const titles = markers.filter((m) => m.step === 'helm-upgrade' && m.kind === 'start').map((m) => m.title);
    expect(titles).toContain('helm upgrade eck-stack to 8.19.26');
    expect(titles).toContain('helm upgrade eck-stack with an image that does not exist');
  });
});

describe('synthetic ECE bridge replays', () => {
  it('parses and derives synthetic-ece-3zone-major and synthetic-ece-failed-rollback with Synthetic replay provenance and no make actor', () => {
    for (const file of ['synthetic-ece-3zone-major.json', 'synthetic-ece-failed-rollback.json']) {
      const full = join(REPLAYS_DIR, file);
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

describe('all replays present in tools/flow/replays (glob)', () => {
  it('validates every replay JSON currently in tools/flow/replays', () => {
    expect(ALL_REPLAY_FILES.length).toBeGreaterThanOrEqual(2);
    for (const file of ALL_REPLAY_FILES) {
      const r = parseReplay(JSON.parse(readFileSync(join(REPLAYS_DIR, file), 'utf8')));
      expect(r, file).not.toBeNull();
      expect(KNOWN_FLOWS).toContain(r!.meta.flow);
      expect(r!.frames.length).toBeGreaterThan(0);
      const badge = replayBadgeInfo(r!.meta);
      if (file.startsWith('synthetic-')) {
        expect(r!.meta.source).toBe('synthetic');
        expect(badge.main).toBe('Synthetic replay');
      } else {
        expect(r!.meta.source).toBe('recorded');
        expect(badge.main).toBe('Recorded run');
      }
    }
  });

  it.skipIf(RECORDED_REPLAY_FILES.length === 0)('validates newly recorded bridge replays when present', () => {
    for (const file of RECORDED_REPLAY_FILES) {
      const replay = parseReplay(JSON.parse(readFileSync(join(REPLAYS_DIR, file), 'utf8')))!;
      expect(replay.meta.source).toBe('recorded');
      for (const f of replay.frames) {
        if (!f.state.run) continue;
        const events = replay.events.slice(0, lastIndexAtOrBefore(replay.events, f.t) + 1);
        const shown = chooseRun(f.state.run, events);
        if (shown?.id !== f.state.run.id) continue;
        expect(shown.steps.map((s) => [s.id, s.status])).toEqual(f.state.run.steps.map((s) => [s.id, s.status]));
        expect(shown.status).toBe(f.state.run.status);
      }
    }
  });
});
