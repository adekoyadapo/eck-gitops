import { readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import type { Replay } from '../../src/contract.ts';
import { parseReplay } from '../../src/lib/parse.ts';
import { snapshotAt } from '../../src/lib/replay.ts';
import { failedStep } from '../../src/lib/run.ts';
import { allNodes } from '../../src/lib/derive.ts';
import { checkReplay } from './check.ts';
import { realRun } from './real.ts';
import { SCENARIOS } from './scenarios.ts';

const dir = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'src', 'replays');
const files = readdirSync(dir).filter((f) => f.endsWith('.json') && f !== 'manifest.json');
const load = (id: string): Replay => parseReplay(JSON.parse(readFileSync(join(dir, `${id}.json`), 'utf8')))!;

describe('shipped replays', () => {
  it('are the expected set', () => {
    expect(files.sort()).toEqual([
      'gitops-patch-8.19.5-8.19.26.json',
      'helm-hypothetical-mid-roll-crash.json',
      'helm-major-8.19.26-9.4.10.json',
      'helm-patch-8.19.5-8.19.26-recorded.json',
      'helm-scenario-app-stopped.json',
      'helm-scenario-bad-tag.json',
      'helm-scenario-kibana-fail.json',
      'helm-scenario-restore-rollback.json',
    ]);
  });

  it('are up to date with the generator', () => {
    for (const build of SCENARIOS) {
      const r = build();
      const onDisk = readFileSync(join(dir, `${r.meta.id}.json`), 'utf8');
      expect(onDisk.trim(), `${r.meta.id} is stale: run npm run gen:replays`).toBe(JSON.stringify(r));
    }
  });

  for (const f of files) {
    describe(f, () => {
      const replay = parseReplay(JSON.parse(readFileSync(join(dir, f), 'utf8')))!;

      it('conforms to the contract and the invariants', () => {
        expect(replay).not.toBeNull();
        expect(checkReplay(replay)).toEqual([]);
        expect(replay.meta.source).toBe(f.endsWith('-recorded.json') ? 'recorded' : 'illustrative');
      });

      it('leaves the run to the events (no run copy in the frames)', () => {
        expect(replay.frames.every((fr) => fr.state.run === null)).toBe(true);
      });

      it('never has more than one Elasticsearch node down while the operator works through its queue', () => {
        for (const frame of replay.frames) {
          for (const es of frame.state.elasticsearch) {
            const down = allNodes(es).filter((n) => n.lifecycle !== 'running' || !n.ready).length;
            const missing = es.nodeSets.reduce((n, s) => n + Math.max(0, s.desiredCount - s.nodes.length), 0);
            if (es.upgradeInProgress.length > 0) expect(down + missing, `${es.name} at ${frame.t}`).toBeLessThanOrEqual(1);
            expect(es.upgradeInProgress.filter((u) => u.status === 'DELETED').length).toBeLessThanOrEqual(1);
          }
        }
      });

      it('writes queue entries the way ECK 3.6.0 does', () => {
        for (const frame of replay.frames) {
          for (const es of frame.state.elasticsearch) {
            const names = es.upgradeInProgress.map((u) => u.name);
            expect(names).toEqual([...names].sort());
            for (const u of es.upgradeInProgress) {
              if (u.status === 'DELETED') expect(u.message).toBe('Deleting pod for rolling upgrade');
              else expect(u.status).toBe('PENDING');
              if (u.predicate) expect(u.message).toBe('Cannot restart node because of failed predicate');
            }
          }
        }
      });

      it('has at most one elected master per cluster', () => {
        for (const frame of replay.frames) {
          for (const es of frame.state.elasticsearch) expect(allNodes(es).filter((n) => n.isElectedMaster).length).toBeLessThanOrEqual(1);
        }
      });

      it('ends in the outcome it advertises', () => {
        expect(snapshotAt(replay, replay.meta.durationMs).run?.status).toBe(replay.meta.outcome);
      });
    });
  }
});

describe('replays based on recorded runs', () => {
  for (const [id, run] of [
    ['helm-major-8.19.26-9.4.10', '20261220-141134'],
    ['helm-scenario-bad-tag', '20261220-143010'],
    ['helm-scenario-kibana-fail', '20261220-143349'],
    ['helm-scenario-restore-rollback', '20261220-143652'],
    ['helm-patch-8.19.5-8.19.26-recorded', '20261220-135648'],
  ] as const) {
    it(`${id} carries run ${run} unchanged`, () => {
      const r = load(id);
      expect(r.meta.basedOn).toBe(run);
      expect(r.events.map((e) => `${e.type} ${e.step ?? ''} ${e.status ?? ''} ${e.detail ?? ''}`)).toEqual(
        realRun(run).map((e) => `${e.type} ${e.step ?? ''} ${e.status ?? ''} ${e.detail ?? ''}`),
      );
    });
  }

  it('keeps the recorded failure of the restore drill at app-start', () => {
    const r = load('helm-scenario-restore-rollback');
    const run = snapshotAt(r, r.meta.durationMs).run!;
    expect(run.status).toBe('failed');
    expect(failedStep(run)?.id).toBe('app-start');
    expect(r.meta.note).toMatch(/ended failed/);
  });

  it('carries no simulated cluster in the recorded failed patch run', () => {
    const r = load('helm-patch-8.19.5-8.19.26-recorded');
    expect(r.frames.every((f) => f.state.elasticsearch.length === 0 && f.state.kibana === null)).toBe(true);
  });
});

describe('Kibana timing (ECK AllowVersion)', () => {
  const delayed = (r: Replay) => r.frames.some((f) => f.state.events.some((e) => e.reason === 'Delayed'));

  it('reports a Delayed event only on a newer minor or major', () => {
    expect(delayed(load('helm-major-8.19.26-9.4.10'))).toBe(true);
    expect(delayed(load('helm-scenario-app-stopped'))).toBe(false);
    expect(delayed(load('gitops-patch-8.19.5-8.19.26'))).toBe(false);
  });

  it('replaces Kibana during the Elasticsearch roll on a patch', () => {
    const r = load('helm-scenario-app-stopped');
    const replaced = r.frames.find((f) => f.state.kibana?.statusVersion === '8.19.26')!;
    const es = replaced.state.elasticsearch[0];
    expect(allNodes(es).some((n) => n.esVersion === '8.19.5')).toBe(true);
  });

  it('holds Kibana in the major run until no joined node runs the old version', () => {
    const r = load('helm-major-8.19.26-9.4.10');
    for (const f of r.frames) {
      const kb = f.state.kibana!;
      const old = allNodes(f.state.elasticsearch[0]).some((n) => n.joined && n.esVersion === '8.19.26');
      if (old) expect(kb.pods.every((p) => p.version === '8.19.26')).toBe(true);
    }
  });
});

describe('rollback scenarios', () => {
  it('overrides only the Elasticsearch image in bad-tag', () => {
    const r = load('helm-scenario-bad-tag');
    const images = new Set(r.frames.flatMap((f) => f.state.kibana?.pods.map((p) => p.image) ?? []));
    expect([...images].some((i) => i.includes('does-not-exist'))).toBe(false);
    const es = new Set(r.frames.flatMap((f) => allNodes(f.state.elasticsearch[0]).map((n) => n.image)));
    expect([...es].some((i) => i.endsWith(':9.5.8-does-not-exist'))).toBe(true);
  });

  it('labels the mid-roll crash as hypothetical', () => {
    const r = load('helm-hypothetical-mid-roll-crash');
    expect(r.meta.title).toMatch(/^Hypothetical/);
    expect(r.meta.note).toMatch(/Hypothetical/);
    expect(r.meta.basedOn).toBeUndefined();
  });

  it('restores in the order of make helm-rollback-restore', () => {
    const r = load('helm-hypothetical-mid-roll-crash');
    const second = r.events.filter((e) => e.run_id === '20261221-101000' && e.type === 'step.start').map((e) => e.step);
    expect(second).toEqual(['restore-check', 'app-stop', 'stack-remove', 'stack-install', 'start-elasticsearch', 'snapshot-repo', 'restore', 'verify-restore', 'start-kibana', 'app-start', 'verify', 'access', 'history']);
  });
});
