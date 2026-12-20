import { readFileSync, readdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { parseReplay } from '../../src/lib/parse.ts';
import { reduceRun } from '../../src/lib/run.ts';
import { snapshotAt } from '../../src/lib/replay.ts';
import { allNodes } from '../../src/lib/derive.ts';
import { checkReplay } from './check.ts';
import { SCENARIOS } from './scenarios.ts';

const dir = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'src', 'replays');
const files = readdirSync(dir).filter((f) => f.endsWith('.json') && f !== 'manifest.json');

describe('shipped replays', () => {
  it('cover the six required scenarios', () => {
    expect(files.sort()).toEqual([
      'gitops-patch-8.19.5-8.19.26.json',
      'helm-bad-tag-rollback.json',
      'helm-kibana-fail-rollback.json',
      'helm-major-live-traffic.json',
      'helm-mid-upgrade-restore.json',
      'helm-patch-app-stopped.json',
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
      const raw = JSON.parse(readFileSync(join(dir, f), 'utf8'));
      const replay = parseReplay(raw)!;

      it('conforms to the contract Replay type and the invariants', () => {
        expect(replay).not.toBeNull();
        expect(checkReplay(replay)).toEqual([]);
        expect(replay.meta.source).toBe('illustrative');
      });

      it('has frame runs that match the events up to that frame', () => {
        for (const frame of replay.frames) {
          const upTo = replay.events.filter((e) => e.t <= frame.t);
          expect(frame.state.run?.steps.map((s) => s.status)).toEqual(reduceRun(upTo)?.steps.map((s) => s.status));
        }
      });

      it('never restarts more than one Elasticsearch node at a time', () => {
        for (const frame of replay.frames) {
          for (const es of frame.state.elasticsearch) {
            if (es.phase === null) continue;
            const down = allNodes(es).filter((n) => n.lifecycle !== 'running' || !n.ready).length;
            const missing = es.nodeSets.reduce((n, s) => n + Math.max(0, s.desiredCount - s.nodes.length), 0);
            if (es.phase === 'ApplyingChanges' && es.upgradeInProgress.length > 0) expect(down + missing, `${es.name} at ${frame.t}`).toBeLessThanOrEqual(1);
          }
        }
      });

      it('has a single elected master per cluster whenever nodes are joined', () => {
        for (const frame of replay.frames) {
          for (const es of frame.state.elasticsearch) {
            const masters = allNodes(es).filter((n) => n.isElectedMaster);
            expect(masters.length).toBeLessThanOrEqual(1);
          }
        }
      });

      it('ends in the outcome it advertises', () => {
        expect(snapshotAt(replay, replay.meta.durationMs).run?.status).toBe(replay.meta.outcome);
      });
    });
  }
});
