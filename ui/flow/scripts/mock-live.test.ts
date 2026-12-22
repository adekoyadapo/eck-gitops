import type { AddressInfo } from 'node:net';
import type { Server } from 'node:http';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { isObj, parseEvent, parseFlowState, parseReplay, parseReplayMeta } from '../src/lib/parse.ts';
import { reduceRun } from '../src/lib/run.ts';
import { startMockLive } from './mock-live.ts';

const DIST = join(dirname(fileURLToPath(import.meta.url)), '..', 'dist');

async function get(base: string, path: string): Promise<unknown> {
  const res = await fetch(`${base}${path}`);
  expect(res.headers.get('content-type')).toContain('application/json');
  return res.json();
}

describe('mock-live bridge', () => {
  let server: Server;
  let idle: Server;
  let base: string;
  let idleBase: string;

  beforeAll(async () => {
    server = await startMockLive({ replay: 'gitops-patch-8.19.5-8.19.26', port: 0, speed: 1, start: 200_000, loop: false, idle: false, dist: DIST, quiet: true });
    idle = await startMockLive({ replay: 'gitops-patch-8.19.5-8.19.26', port: 0, speed: 1, start: 0, loop: false, idle: true, dist: DIST, quiet: true });
    base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/api/flow`;
    idleBase = `http://127.0.0.1:${(idle.address() as AddressInfo).port}/api/flow`;
  });
  afterAll(() => {
    server.closeAllConnections();
    server.close();
    idle.close();
  });

  it('answers health', async () => {
    expect(await get(base, '/health')).toEqual({ ok: true });
  });

  it('serves a live FlowState with times shifted to now', async () => {
    const s = parseFlowState(await get(base, '/state'));
    expect(s?.mode).toBe('live');
    expect(s?.flow).toBe('gitops');
    expect(s?.run?.status).toBe('running');
    const started = Date.parse(s!.run!.startedAt);
    expect(Date.now() - started).toBeGreaterThan(190_000);
    expect(Date.now() - started).toBeLessThan(215_000);
  });

  it('serves events with increasing seq and honours after=', async () => {
    const all = (await get(base, '/events?after=0')) as { events: unknown[] };
    const events = all.events.map(parseEvent);
    expect(events.length).toBeGreaterThan(5);
    expect(events.every((e) => e !== null)).toBe(true);
    const seqs = events.map((e) => e!.seq!);
    expect(seqs).toEqual([...seqs].sort((a, b) => a - b));
    expect(reduceRun(events.filter((e) => e !== null))?.id).toBeTruthy();
    const tail = (await get(base, `/events?after=${seqs[seqs.length - 3]}`)) as { events: unknown[] };
    expect(tail.events.length).toBeGreaterThanOrEqual(2);
  });

  it('reports generation and lastSeq, and answers a stale generation with everything (contract §7)', async () => {
    const page = (await get(base, '/events?after=0')) as { events: unknown[]; generation: number; lastSeq: number };
    expect(page.generation).toBe(1);
    expect(page.lastSeq).toBe(page.events.length);
    const same = (await get(base, `/events?after=${page.lastSeq}&gen=1`)) as { events: unknown[] };
    expect(same.events.length).toBeLessThanOrEqual(1);
    const stale = (await get(base, `/events?after=${page.lastSeq}&gen=7`)) as { events: unknown[] };
    expect(stale.events.length).toBeGreaterThanOrEqual(page.events.length);
  });

  it('lists and serves replays', async () => {
    const list = (await get(base, '/replays')) as { replays: unknown[] };
    const metas = list.replays.map(parseReplayMeta);
    expect(metas.length).toBeGreaterThanOrEqual(4);
    const r = parseReplay(await get(base, `/replays/${metas[0]!.id}`));
    expect(r?.meta.id).toBe(metas[0]!.id);
  });

  it('streams state, flow and keeps the connection open', async () => {
    const ctl = new AbortController();
    const res = await fetch(`${base}/stream`, { signal: ctl.signal });
    expect(res.headers.get('content-type')).toContain('text/event-stream');
    const reader = res.body!.getReader();
    const { value } = await reader.read();
    const text = new TextDecoder().decode(value);
    expect(text).toMatch(/^event: state\ndata: \{/);
    const data = JSON.parse(text.split('\n')[1].slice(6));
    expect(isObj(data) && data.mode).toBe('live');
    ctl.abort();
  });

  it('reports idle when there is no cluster', async () => {
    const s = parseFlowState(await get(idleBase, '/state'));
    expect(s?.mode).toBe('idle');
    expect(s?.errors.length).toBeGreaterThan(0);
    expect(await get(idleBase, '/events?after=0')).toEqual({ events: [], generation: 1, lastSeq: 0 });
  });
});
