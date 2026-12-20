// Illustrative replays shipped in the bundle. The manifest is small and loaded
// eagerly; each replay is a separate chunk loaded on demand.
import type { Replay, ReplayMeta } from '../contract.ts';
import { isObj, parseReplay, parseReplayMeta } from '../lib/parse.ts';
import manifest from '../replays/manifest.json';

const loaders = import.meta.glob<{ default: unknown }>(['../replays/*.json', '!../replays/manifest.json']);

export const BUNDLED_REPLAYS: ReplayMeta[] = (isObj(manifest) && Array.isArray(manifest.replays) ? manifest.replays : [])
  .map(parseReplayMeta)
  .filter((m): m is ReplayMeta => m !== null);

export function isBundled(id: string): boolean {
  return `../replays/${id}.json` in loaders;
}

export async function loadBundledReplay(id: string): Promise<Replay> {
  const load = loaders[`../replays/${id}.json`];
  if (!load) throw new Error(`No bundled replay ${id}`);
  const mod = await load();
  const r = parseReplay(mod.default);
  if (!r) throw new Error(`Bundled replay ${id} is not a valid Replay`);
  return r;
}
