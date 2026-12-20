import { useCallback, useEffect, useRef, useState } from 'react';
import type { FlowEvent, FlowState } from '../contract.ts';
import { diffStates, ms, type AppSample, type ObservedAction } from '../lib/derive.ts';
import { applyEventsPage, lastSeq, type EventsPage } from '../lib/run.ts';
import { fetchEvents, fetchState, openStream } from './api.ts';

export type ProbeStatus = 'probing' | 'live' | 'idle' | 'unreachable';

export interface Probe {
  status: ProbeStatus;
  state: FlowState | null;
  error: string | null;
}

/** Asks the bridge for state on load and every so often after (contract §5). */
export function useBridgeProbe(intervalMs = 15000): Probe {
  const [probe, setProbe] = useState<Probe>({ status: 'probing', state: null, error: null });
  useEffect(() => {
    let alive = true;
    const ctl = new AbortController();
    const check = async () => {
      try {
        const s = await fetchState(ctl.signal);
        if (alive) setProbe({ status: s.mode === 'live' ? 'live' : 'idle', state: s, error: null });
      } catch (err) {
        if (alive) setProbe({ status: 'unreachable', state: null, error: err instanceof Error ? err.message : String(err) });
      }
    };
    void check();
    const timer = setInterval(check, intervalMs);
    return () => {
      alive = false;
      ctl.abort();
      clearInterval(timer);
    };
  }, [intervalMs]);
  return probe;
}

export type Connection = 'connecting' | 'stream' | 'polling' | 'lost';

export interface LiveData {
  state: FlowState | null;
  events: FlowEvent[];
  /** State changes seen while following the current run; cleared when the run changes. */
  observed: ObservedAction[];
  connection: Connection;
  lastUpdate: number | null;
  /** Recent app readings, oldest first, for rates over a window. */
  appSamples: AppSample[];
}

const OBSERVED_LIMIT = 600;
const APP_SAMPLE_MS = 120_000;
const POLL_MS = 3000;

/** Follows the bridge while `active`: SSE first, polling when the stream drops. */
export function useLive(active: boolean, initial: FlowState | null): LiveData {
  const [data, setData] = useState<LiveData>({ state: initial, events: [], observed: [], connection: 'connecting', lastUpdate: null, appSamples: [] });
  const prevState = useRef<FlowState | null>(initial);
  const eventsRef = useRef<FlowEvent[]>([]);
  const genRef = useRef<number | undefined>(undefined);

  const takeState = useCallback((s: FlowState) => {
    const before = prevState.current;
    const newRun = (before?.run?.id ?? null) !== (s.run?.id ?? null);
    const changes = newRun ? [] : diffStates(before, s, s.generatedAt);
    prevState.current = s;
    const at = ms(s.generatedAt) ?? Date.now();
    setData((d) => ({
      ...d,
      state: s,
      lastUpdate: Date.now(),
      observed: newRun ? [] : changes.length ? [...d.observed, ...changes].slice(-OBSERVED_LIMIT) : d.observed,
      appSamples: [...d.appSamples.filter((x) => x.at < at && x.at >= at - APP_SAMPLE_MS), { at, app: s.app }],
    }));
  }, []);

  /** True when the bridge's events file was replaced and a full re-read is needed. */
  const takeEvents = useCallback((page: EventsPage, replace = false): boolean => {
    const next = replace
      ? { events: page.events, generation: page.generation ?? genRef.current, reset: genRef.current !== undefined && page.generation !== genRef.current }
      : applyEventsPage(eventsRef.current, genRef.current, page);
    eventsRef.current = next.events;
    genRef.current = next.generation;
    setData((d) => ({ ...d, events: next.events, lastUpdate: Date.now(), observed: next.reset ? [] : d.observed }));
    return !replace && next.reset && page.generation === undefined;
  }, []);

  useEffect(() => {
    if (!active) return;
    let alive = true;
    const ctl = new AbortController();
    let pollTimer: ReturnType<typeof setInterval> | null = null;

    const resync = async () => {
      try {
        const all = await fetchEvents(0, undefined, ctl.signal);
        if (alive) takeEvents(all, true);
      } catch {
        /* the next poll or stream message tries again */
      }
    };

    const poll = async () => {
      try {
        const s = await fetchState(ctl.signal);
        if (!alive) return;
        takeState(s);
        const fresh = await fetchEvents(lastSeq(eventsRef.current), genRef.current, ctl.signal);
        if (!alive) return;
        if (takeEvents(fresh)) await resync();
        setData((d) => (d.connection === 'stream' ? d : { ...d, connection: 'polling' }));
      } catch {
        if (alive) setData((d) => (d.connection === 'stream' ? d : { ...d, connection: 'lost' }));
      }
    };

    const startPolling = () => {
      if (pollTimer) return;
      pollTimer = setInterval(poll, POLL_MS);
      void poll();
    };
    const stopPolling = () => {
      if (pollTimer) clearInterval(pollTimer);
      pollTimer = null;
    };

    void (async () => {
      try {
        takeState(await fetchState(ctl.signal));
      } catch {
        /* stream or polling will pick it up */
      }
      await resync();
    })();

    const close = openStream({
      onOpen: () => {
        stopPolling();
        setData((d) => ({ ...d, connection: 'stream' }));
        // Catch up on anything written between the first read and the stream opening;
        // later reconnects send Last-Event-ID and the bridge replays the backlog.
        void (async () => {
          try {
            const fresh = await fetchEvents(lastSeq(eventsRef.current), genRef.current, ctl.signal);
            if (alive && takeEvents(fresh)) await resync();
          } catch {
            /* ignore */
          }
        })();
      },
      onError: () => {
        setData((d) => ({ ...d, connection: 'polling' }));
        startPolling();
      },
      onState: (s) => {
        if (alive) takeState(s);
      },
      onEvent: (e) => {
        if (alive && takeEvents({ events: [e] })) void resync();
      },
    });

    return () => {
      alive = false;
      ctl.abort();
      stopPolling();
      close();
    };
  }, [active, takeEvents, takeState]);

  return data;
}
