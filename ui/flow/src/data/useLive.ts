import { useCallback, useEffect, useRef, useState } from 'react';
import type { FlowEvent, FlowState } from '../contract.ts';
import { diffStates, type ObservedAction } from '../lib/derive.ts';
import { appendEvents, lastSeq } from '../lib/run.ts';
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
  observed: ObservedAction[];
  connection: Connection;
  lastUpdate: number | null;
}

const OBSERVED_LIMIT = 600;
const POLL_MS = 3000;

/** Follows the bridge while `active`: SSE first, polling when the stream drops. */
export function useLive(active: boolean, initial: FlowState | null): LiveData {
  const [data, setData] = useState<LiveData>({ state: initial, events: [], observed: [], connection: 'connecting', lastUpdate: null });
  const prevState = useRef<FlowState | null>(initial);
  const eventsRef = useRef<FlowEvent[]>([]);

  const takeState = useCallback((s: FlowState) => {
    const changes = diffStates(prevState.current, s, s.generatedAt);
    prevState.current = s;
    setData((d) => ({
      ...d,
      state: s,
      lastUpdate: Date.now(),
      observed: changes.length ? [...d.observed, ...changes].slice(-OBSERVED_LIMIT) : d.observed,
    }));
  }, []);

  const takeEvents = useCallback((incoming: FlowEvent[], replace = false): boolean => {
    const { events, reset } = replace ? { events: incoming, reset: false } : appendEvents(eventsRef.current, incoming);
    eventsRef.current = events;
    setData((d) => ({ ...d, events, lastUpdate: Date.now() }));
    return reset;
  }, []);

  useEffect(() => {
    if (!active) return;
    let alive = true;
    const ctl = new AbortController();
    let pollTimer: ReturnType<typeof setInterval> | null = null;

    const resync = async () => {
      try {
        const all = await fetchEvents(0, ctl.signal);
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
        const fresh = await fetchEvents(lastSeq(eventsRef.current), ctl.signal);
        if (!alive) return;
        if (fresh.length && takeEvents(fresh)) await resync();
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
        // Events written while disconnected are not replayed by the stream.
        void (async () => {
          try {
            const fresh = await fetchEvents(lastSeq(eventsRef.current), ctl.signal);
            if (alive && fresh.length && takeEvents(fresh)) await resync();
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
        if (alive && takeEvents([e])) void resync();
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
