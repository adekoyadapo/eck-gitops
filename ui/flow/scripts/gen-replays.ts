// Regenerates the illustrative replays in src/replays/ from scripts/replays/scenarios.ts.
//   npm run gen:replays
import { mkdirSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { ReplayMeta } from '../src/contract.ts';
import { parseReplay } from '../src/lib/parse.ts';
import { SCENARIOS } from './replays/scenarios.ts';
import { checkReplay } from './replays/check.ts';

const here = dirname(fileURLToPath(import.meta.url));
const outDir = join(here, '..', 'src', 'replays');
mkdirSync(outDir, { recursive: true });
for (const f of readdirSync(outDir)) if (f.endsWith('.json')) rmSync(join(outDir, f));

const metas: ReplayMeta[] = [];
let failed = false;
for (const build of SCENARIOS) {
  const replay = build();
  const problems = checkReplay(replay);
  const reparsed = parseReplay(JSON.parse(JSON.stringify(replay)));
  if (!reparsed) problems.push('does not survive parseReplay');
  if (problems.length) {
    failed = true;
    console.error(`✗ ${replay.meta.id}\n  ${problems.join('\n  ')}`);
    continue;
  }
  const file = join(outDir, `${replay.meta.id}.json`);
  writeFileSync(file, JSON.stringify(replay) + '\n');
  metas.push(replay.meta);
  const kb = Math.round(JSON.stringify(replay).length / 1024);
  console.log(`✓ ${replay.meta.id}: ${replay.frames.length} frames, ${replay.events.length} events, ${Math.round(replay.meta.durationMs / 1000)} s, ${kb} KB`);
}
writeFileSync(join(outDir, 'manifest.json'), JSON.stringify({ replays: metas }, null, 2) + '\n');
if (failed) process.exit(1);
