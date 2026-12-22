import { readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import type { Replay } from '../../src/contract.ts';
import { parseReplay } from '../../src/lib/parse.ts';
import { snapshotAt } from '../../src/lib/replay.ts';
import { allNodes } from '../../src/lib/derive.ts';
import { checkReplay } from './check.ts';
import { SCENARIOS } from './scenarios.ts';

const dir = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'src', 'replays');
const files = readdirSync(dir).filter((f) => f.endsWith('.json') && f !== 'manifest.json');
const load = (id: string): Replay => parseReplay(JSON.parse(readFileSync(join(dir, `${id}.json`), 'utf8')))!;

describe('shipped replays', () => {
  it('are the expected synthetic/illustrative set with no pre-recorded runs', () => {
    expect(files.sort()).toEqual([
      'gitops-patch-8.19.5-8.19.26.json',
      'helm-hypothetical-mid-roll-crash.json',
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
        expect(replay.meta.source).toBe('illustrative');
        expect(replay.meta.basedOn).toBeUndefined();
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

describe('Kibana timing (ECK AllowVersion)', () => {
  const delayed = (r: Replay) => r.frames.some((f) => f.state.events.some((e) => e.reason === 'Delayed'));

  it('reports a Delayed event only on a newer minor or major', () => {
    expect(delayed(load('helm-hypothetical-mid-roll-crash'))).toBe(true);
    expect(delayed(load('gitops-patch-8.19.5-8.19.26'))).toBe(false);
  });

  it('changes Kibana in GitOps wave 20, after every es01 node reports the target', () => {
    const r = load('gitops-patch-8.19.5-8.19.26');
    const first = r.frames.find((f) => f.state.kibana?.pods.some((p) => p.version === '8.19.26'))!;
    const es = first.state.elasticsearch.find((e) => e.name === 'es01')!;
    expect(allNodes(es).every((n) => n.esVersion === '8.19.26')).toBe(true);
  });

  it('holds Kibana in helm-hypothetical-mid-roll-crash while joined nodes still run 9.4.10', () => {
    const r = load('helm-hypothetical-mid-roll-crash');
    for (const f of r.frames) {
      const kb = f.state.kibana;
      const es = f.state.elasticsearch[0];
      if (!kb || !es) continue;
      const old = allNodes(es).some((n) => n.joined && n.esVersion === '9.4.10');
      if (old) expect(kb.pods.every((p) => p.version === '9.4.10')).toBe(true);
    }
  });
});

describe('rollback scenarios', () => {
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
