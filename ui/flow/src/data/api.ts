// Client for the flow bridge (docs/flow/CONTRACT.md §3). Paths are absolute:
// the bridge serves the UI at `/` and the API under `/api/flow/`.
import type { FlowEvent, FlowState, Replay, ReplayMeta } from '../contract.ts';
import { isObj, parseEvent, parseFlowState, parseReplay, parseReplayMeta } from '../lib/parse.ts';
import type { EventsPage } from '../lib/run.ts';

export const API_BASE = '/api/flow';

async function getJson(path: string, timeoutMs: number, signal?: AbortSignal): Promise<unknown> {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(new DOMException('timeout', 'TimeoutError')), timeoutMs);
  const onAbort = () => ctl.abort(signal?.reason);
  signal?.addEventListener('abort', onAbort, { once: true });
  try {
    const res = await fetch(`${API_BASE}${path}`, { signal: ctl.signal, headers: { accept: 'application/json' }, cache: 'no-store' });
    if (!res.ok) throw new Error(`${path}: HTTP ${res.status}`);
    const type = res.headers.get('content-type') ?? '';
    // A static server without the bridge answers index.html for every path.
    if (!type.includes('json')) throw new Error(`${path}: not JSON (${type || 'no content type'})`);
    return await res.json();
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', onAbort);
  }
}

export async function fetchState(signal?: AbortSignal): Promise<FlowState> {
  const raw = await getJson('/state', 3000, signal);
  const s = parseFlowState(raw);
  if (!s) throw new Error('/state: not a FlowState');
  return s;
}

/** `gen` is the generation the caller holds; a stale one makes the bridge answer with everything (§7). */
export async function fetchEvents(after: number, gen?: number, signal?: AbortSignal): Promise<EventsPage> {
  const q = new URLSearchParams({ after: String(after) });
  if (gen !== undefined) q.set('gen', String(gen));
  const raw = await getJson(`/events?${q.toString()}`, 4000, signal);
  if (!isObj(raw) || !Array.isArray(raw.events)) return { events: [] };
  const page: EventsPage = { events: raw.events.map(parseEvent).filter((e): e is FlowEvent => e !== null) };
  if (typeof raw.generation === 'number') page.generation = raw.generation;
  if (typeof raw.lastSeq === 'number') page.lastSeq = raw.lastSeq;
  return page;
}

export async function fetchReplayList(signal?: AbortSignal): Promise<ReplayMeta[]> {
  const raw = await getJson('/replays', 4000, signal);
  if (!isObj(raw) || !Array.isArray(raw.replays)) return [];
  return raw.replays.map(parseReplayMeta).filter((m): m is ReplayMeta => m !== null);
}

export async function fetchReplay(id: string, signal?: AbortSignal): Promise<Replay> {
  const raw = await getJson(`/replays/${encodeURIComponent(id)}`, 20000, signal);
  const r = parseReplay(raw);
  if (!r) throw new Error(`replay ${id}: not a Replay`);
  return r;
}

export interface StreamHandlers {
  onState: (s: FlowState) => void;
  onEvent: (e: FlowEvent) => void;
  onOpen: () => void;
  onError: () => void;
}

/** Opens the SSE stream. Returns a closer. EventSource reconnects on its own. */
export function openStream(h: StreamHandlers): () => void {
  if (typeof EventSource === 'undefined') {
    h.onError();
    return () => {};
  }
  const es = new EventSource(`${API_BASE}/stream`);
  es.addEventListener('open', () => h.onOpen());
  es.addEventListener('error', () => h.onError());
  es.addEventListener('state', (m) => {
    try {
      const s = parseFlowState(JSON.parse((m as MessageEvent<string>).data));
      if (s) h.onState(s);
    } catch {
      /* ignore a malformed frame; the next one replaces it */
    }
  });
  es.addEventListener('flow', (m) => {
    try {
      const e = parseEvent(JSON.parse((m as MessageEvent<string>).data));
      if (e) h.onEvent(e);
    } catch {
      /* ignore */
    }
  });
  return () => es.close();
}
