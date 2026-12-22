// Local stand-in for the flow bridge: implements the contract endpoints by
// playing a replay as if it were happening now, and serves dist/.
//
//   npm run mock-live                               # gitops-patch-8.19.5-8.19.26 on :8097
//   npm run mock-live -- --replay helm-hypothetical-mid-roll-crash --speed 4 --loop
//   npm run mock-live -- --start 120000 --port 8096 # begin two minutes in
// The real bridge uses 8098 (and 8099 for a second one); the mock stays off them.
// Each loop is a new events "generation" (contract §7), as if events.jsonl had been replaced.
//   npm run mock-live -- --idle                     # bridge up, no cluster (mode "idle")
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import type { Server, ServerResponse } from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import type { FlowEvent, FlowState, Replay, ReplayMeta } from '../src/contract.ts';
import { emptyState, parseReplay, parseReplayMeta } from '../src/lib/parse.ts';
import { lastIndexAtOrBefore, replayEpoch } from '../src/lib/replay.ts';
import { reduceRun } from '../src/lib/run.ts';
import { startServer } from './lib/serve.ts';

const here = dirname(fileURLToPath(import.meta.url));
const ROOT = join(here, '..');
const BUNDLED = join(ROOT, 'src', 'replays');
const RECORDED = join(ROOT, '..', '..', 'tools', 'flow', 'replays');

export interface MockOptions {
  replay: string;
  port: number;
  speed: number;
  start: number;
  loop: boolean;
  idle: boolean;
  dist: string;
  quiet?: boolean;
}

function loadReplayFile(file: string): Replay {
  const r = parseReplay(JSON.parse(readFileSync(file, 'utf8')));
  if (!r) throw new Error(`${file} is not a Replay`);
  return r;
}

function replayFiles(): { id: string; file: string; source: 'bundled' | 'recorded' }[] {
  const out: { id: string; file: string; source: 'bundled' | 'recorded' }[] = [];
  for (const [dir, source] of [
    [RECORDED, 'recorded'],
    [BUNDLED, 'bundled'],
  ] as const) {
    if (!existsSync(dir)) continue;
    for (const f of readdirSync(dir)) {
      if (!f.endsWith('.json') || f === 'manifest.json') continue;
      const id = f.slice(0, -5);
      if (!out.some((x) => x.id === id)) out.push({ id, file: join(dir, f), source });
    }
  }
  return out;
}

const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$/;

/** Deep-copies a value, mapping every ISO timestamp through `f`. */
function shiftTimes<T>(v: T, f: (ms: number) => number): T {
  if (typeof v === 'string') return (ISO.test(v) ? new Date(f(Date.parse(v))).toISOString() : v) as T;
  if (Array.isArray(v)) return v.map((x) => shiftTimes(x, f)) as T;
  if (v && typeof v === 'object') {
    const o: Record<string, unknown> = {};
    for (const [k, x] of Object.entries(v)) o[k] = shiftTimes(x, f);
    return o as T;
  }
  return v;
}

export async function startMockLive(o: MockOptions): Promise<Server> {
  const files = replayFiles();
  const entry = files.find((f) => f.id === o.replay);
  if (!entry) throw new Error(`No replay "${o.replay}". Known: ${files.map((f) => f.id).join(', ')}`);
  const replay = loadReplayFile(entry.file);
  const duration = replay.meta.durationMs;
  const epoch = replayEpoch(replay);
  const hold = 12_000; // pause on the last frame before looping
  let wallStart = Date.now();

  /** Current replay time, and which loop we are in. */
  const clock = () => {
    const elapsed = (Date.now() - wallStart) * o.speed + o.start;
    if (!o.loop) return { t: Math.min(elapsed, duration), loop: 0 };
    const span = duration + hold * o.speed;
    return { t: Math.min(elapsed % span, duration), loop: Math.floor(elapsed / span) };
  };

  // Replay time `tReplayMs` maps to wall time so that `o.start` is "now" at startup.
  const mapper = (loop: number) => {
    const span = duration + hold * o.speed;
    const loopWall = wallStart + ((loop * span - o.start) / o.speed);
    return (ts: number) => loopWall + (ts - epoch) / o.speed;
  };

  const runSuffix = (loop: number) => (loop === 0 ? '' : `-loop${loop}`);
  const renameRun = <T>(v: T, loop: number): T => {
    if (loop === 0) return v;
    const s = JSON.stringify(v).replaceAll(`"${replay.events[0]?.run_id}"`, `"${replay.events[0]?.run_id}${runSuffix(loop)}"`);
    return JSON.parse(s) as T;
  };

  const stateAt = (): FlowState => {
    if (o.idle) {
      const s = emptyState();
      s.generatedAt = new Date().toISOString();
      s.errors = ['kubectl: no flow cluster context reachable (mock --idle)'];
      return s;
    }
    const { t, loop } = clock();
    const frame = replay.frames[Math.max(0, lastIndexAtOrBefore(replay.frames, t))];
    const s = renameRun(shiftTimes(frame.state, mapper(loop)), loop);
    s.mode = 'live';
    s.generatedAt = new Date().toISOString();
    // Like the bridge, the state carries the run reduced from the events so far.
    s.run = reduceRun(eventsUpTo());
    return s;
  };

  const eventsUpTo = (): FlowEvent[] => {
    if (o.idle) return [];
    const { t, loop } = clock();
    const n = lastIndexAtOrBefore(replay.events, t) + 1;
    const f = mapper(loop);
    return replay.events.slice(0, n).map((e, i) => {
      const { t: _t, ...rest } = e;
      return renameRun(shiftTimes({ ...rest, seq: i + 1 } as FlowEvent, f), loop);
    });
  };

  const metas = (): ReplayMeta[] =>
    files
      .map((f) => {
        if (f.source === 'bundled') {
          const manifest = JSON.parse(readFileSync(join(BUNDLED, 'manifest.json'), 'utf8')) as { replays: unknown[] };
          return manifest.replays.map(parseReplayMeta).find((m) => m?.id === f.id) ?? null;
        }
        try {
          return loadReplayFile(f.file).meta;
        } catch {
          return null;
        }
      })
      .filter((m): m is ReplayMeta => m !== null);

  const json = (res: ServerResponse, body: unknown, status = 200) => {
    res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
    res.end(JSON.stringify(body));
  };

  const server = await startServer({
    root: o.dist,
    port: o.port,
    api: (req, res, url) => {
      const p = url.pathname;
      if (!p.startsWith('/api/flow/')) return false;
      if (p === '/api/flow/health') return json(res, { ok: true }), true;
      if (p === '/api/flow/state') return json(res, stateAt()), true;
      if (p === '/api/flow/events') {
        const generation = clock().loop + 1;
        const gen = url.searchParams.get('gen');
        const all = eventsUpTo();
        const lastSeq = all.length;
        let after = Number(url.searchParams.get('after') ?? 0) || 0;
        // A stale generation, or an `after` beyond the file, gets everything (contract §7).
        if ((gen !== null && Number(gen) !== generation) || after > lastSeq) after = 0;
        return json(res, { events: all.filter((e) => (e.seq ?? 0) > after), generation, lastSeq }), true;
      }
      if (p === '/api/flow/replays') return json(res, { replays: metas() }), true;
      if (p.startsWith('/api/flow/replays/')) {
        const id = decodeURIComponent(p.slice('/api/flow/replays/'.length));
        const f = files.find((x) => x.id === id);
        if (!f) return json(res, { error: `no replay ${id}` }, 404), true;
        res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
        res.end(readFileSync(f.file));
        return true;
      }
      if (p === '/api/flow/stream') {
        res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-store', connection: 'keep-alive' });
        const send = (event: string, data: unknown, id?: number) => res.write(`${id !== undefined ? `id: ${id}\n` : ''}event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
        const resume = Number(url.searchParams.get('after') ?? req.headers['last-event-id'] ?? NaN);
        let sent = Number.isFinite(resume) && resume <= eventsUpTo().length ? resume : eventsUpTo().length;
        let lastFrame = -1;
        let lastLoop = clock().loop;
        let lastState = 0;
        const tick = () => {
          const { t, loop } = clock();
          if (loop !== lastLoop) {
            lastLoop = loop;
            sent = 0;
          }
          const evs = eventsUpTo();
          for (const e of evs.slice(sent)) send('flow', e, e.seq);
          sent = evs.length;
          const fi = lastIndexAtOrBefore(replay.frames, t);
          if (fi !== lastFrame || Date.now() - lastState >= 5000) {
            lastFrame = fi;
            lastState = Date.now();
            send('state', stateAt());
          }
        };
        tick();
        const timer = setInterval(tick, 250);
        const ping = setInterval(() => send('ping', { ts: new Date().toISOString() }), 15_000);
        req.on('close', () => {
          clearInterval(timer);
          clearInterval(ping);
        });
        return true;
      }
      return json(res, { error: 'unknown endpoint' }, 404), true;
    },
  });
  if (!o.quiet) {
    const where = `http://127.0.0.1:${o.port}`;
    console.log(`mock-live: ${o.idle ? 'idle bridge (no cluster)' : `playing "${replay.meta.title}" (${entry.source}) at ${o.speed}x${o.loop ? ', looping' : ''}`}`);
    console.log(`mock-live: API ${where}/api/flow/state · UI ${where}/`);
  }
  // Re-anchor for an exact start when the server is ready.
  wallStart = Date.now();
  return server;
}

const isMain = process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1];
if (isMain) {
  const { values } = parseArgs({
    options: {
      replay: { type: 'string', default: 'gitops-patch-8.19.5-8.19.26' },
      port: { type: 'string', default: process.env.FLOW_PORT ?? '8097' },
      speed: { type: 'string', default: '1' },
      start: { type: 'string', default: '0' },
      loop: { type: 'boolean', default: false },
      idle: { type: 'boolean', default: false },
      dist: { type: 'string', default: join(ROOT, 'dist') },
    },
  });
  startMockLive({
    replay: values.replay!,
    port: Number(values.port),
    speed: Math.max(0.1, Number(values.speed) || 1),
    start: Math.max(0, Number(values.start) || 0),
    loop: !!values.loop,
    idle: !!values.idle,
    dist: values.dist!,
  }).catch((err: unknown) => {
    console.error(String(err instanceof Error ? err.message : err));
    process.exit(1);
  });
}
