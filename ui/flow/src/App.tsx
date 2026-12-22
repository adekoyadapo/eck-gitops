import { useCallback, useEffect, useMemo, useState } from 'react';
import { MotionConfig } from 'motion/react';
import type { Replay, ReplayMeta } from './contract.ts';
import { fetchReplay, fetchReplayList } from './data/api.ts';
import { BUNDLED_REPLAYS, isBundled, loadBundledReplay } from './data/bundled.ts';
import { useBridgeProbe, useLive } from './data/useLive.ts';
import { useReplayPlayer } from './data/useReplayPlayer.ts';
import { flowInfo } from './lib/actors.ts';
import { appLimitPct, APP_WINDOW_MS, observeFrames, readApp, windowStart } from './lib/derive.ts';
import { readOptions, writeOptions } from './lib/options.ts';
import { emptyState, KNOWN_FLOWS } from './lib/parse.ts';
import { lastIndexAtOrBefore, mergeReplays, replayEpoch } from './lib/replay.ts';
import { chooseRun } from './lib/run.ts';
import { ViewContext, type Mode, type View } from './view.ts';
import { ActorRail } from './components/ActorRail.tsx';
import { ClusterView } from './components/ClusterView.tsx';
import { HoverCard } from './components/HoverCard.tsx';
import { HoverProvider } from './components/hover.tsx';
import { Pipeline } from './components/Pipeline.tsx';
import { ProductionFlyout } from './components/ProductionFlyout.tsx';
import { StoryBand } from './components/StoryBand.tsx';
import { TechPanel } from './components/TechPanel.tsx';
import { TopBar, type FlowTab } from './components/TopBar.tsx';
import { LiveStrip, Transport } from './components/Transport.tsx';
import { FlowSlot, Loading } from './components/Slots.tsx';

const opts = readOptions();

function useNow(active: boolean, everyMs = 1000): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!active) return;
    const t = setInterval(() => setNow(Date.now()), everyMs);
    return () => clearInterval(t);
  }, [active, everyMs]);
  return now;
}

export function App() {
  const probe = useBridgeProbe();
  const [chosenMode, setChosenMode] = useState<Mode | null>(opts.mode ?? null);
  const [autoMode, setAutoMode] = useState<Mode | null>(null);
  const [bridgeReplays, setBridgeReplays] = useState<ReplayMeta[]>([]);
  const [bridgeReplaysFetched, setBridgeReplaysFetched] = useState(false);
  const replaysLoaded = probe.status === 'unreachable' || bridgeReplaysFetched;
  const [selectedFlow, setSelectedFlow] = useState<string | null>(opts.flow ?? null);
  const [replayId, setReplayId] = useState<string | null>(opts.replay ?? null);
  const [replay, setReplay] = useState<Replay | null>(null);
  const [replayError, setReplayError] = useState<string | null>(null);
  const [flyout, setFlyout] = useState(!!opts.flyout);

  // Contract §5: the first answer from the bridge decides the starting mode.
  useEffect(() => {
    if (autoMode || probe.status === 'probing') return;
    setAutoMode(probe.status === 'live' ? 'live' : 'replay');
  }, [probe.status, autoMode]);
  const mode: Mode | null = chosenMode ?? autoMode;
  const liveAvailable = probe.status === 'live';

  // Recorded replays are listed by the bridge when it is there.
  useEffect(() => {
    if (probe.status === 'unreachable' || probe.status === 'probing') return;
    const ctl = new AbortController();
    fetchReplayList(ctl.signal)
      .then((list) => {
        setBridgeReplays(list);
        setBridgeReplaysFetched(true);
      })
      .catch(() => {
        setBridgeReplays([]);
        setBridgeReplaysFetched(true);
      });
    return () => ctl.abort();
  }, [probe.status]);

  const replays = useMemo(() => mergeReplays(BUNDLED_REPLAYS, bridgeReplays), [bridgeReplays]);

  const live = useLive(mode === 'live', probe.state);
  const liveFlow = live.state?.flow ?? probe.state?.flow ?? null;

  // Which flow is on screen.
  const replayMeta = replays.find((r) => r.id === replayId) ?? null;
  const flow = mode === 'live' ? (liveFlow ?? live.state?.run?.flow ?? null) : (selectedFlow ?? replayMeta?.flow ?? replays[0]?.flow ?? null);

  // In replay mode, keep a replay selected that matches the flow.
  useEffect(() => {
    if (mode !== 'replay') return;
    const current = replays.find((r) => r.id === replayId);
    if (current && (!selectedFlow || current.flow === selectedFlow)) return;
    if (replayId && !current && !isBundled(replayId) && !replaysLoaded) return;
    if (selectedFlow && !isBundled(replayId ?? '') && !replaysLoaded && !replays.some((r) => r.flow === selectedFlow)) return;
    const pick = replays.find((r) => !selectedFlow || r.flow === selectedFlow) ?? null;
    if (pick?.id !== replayId) setReplayId(pick?.id ?? null);
  }, [mode, replays, replayId, selectedFlow, replaysLoaded]);

  // Load the selected replay: from the bridge when it lists a recorded copy, otherwise from the bundle.
  useEffect(() => {
    if (mode !== 'replay' || !replayId) return;
    if (replay?.meta.id === replayId) return;
    let alive = true;
    setReplayError(null);
    const fromBridge = bridgeReplays.some((r) => r.id === replayId && (r.source === 'recorded' || r.source === 'synthetic'));
    const load = isBundled(replayId) && !fromBridge ? loadBundledReplay(replayId) : fetchReplay(replayId);
    load
      .then((r) => alive && setReplay(r))
      .catch((err: unknown) => alive && setReplayError(`Could not load replay ${replayId}: ${err instanceof Error ? err.message : String(err)}`));
    return () => {
      alive = false;
    };
  }, [mode, replayId, replay, bridgeReplays]);

  useEffect(() => {
    if (mode) writeOptions({ mode, replay: replayId, flow: mode === 'replay' ? flow : null });
  }, [mode, replayId, flow]);

  const shownReplay = mode === 'replay' && replay && replay.meta.id === replayId ? replay : null;
  const player = useReplayPlayer(shownReplay, { t: opts.t, speed: opts.speed, paused: opts.paused });

  // Replay view: recomputed only when the frame or the number of events changes.
  const observedAll = useMemo(() => (shownReplay ? observeFrames(shownReplay.frames) : []), [shownReplay]);
  const frameIndex = shownReplay ? Math.max(0, lastIndexAtOrBefore(shownReplay.frames, player.t)) : -1;
  const eventCount = shownReplay ? lastIndexAtOrBefore(shownReplay.events, player.t) + 1 : 0;
  const replayCore = useMemo(() => {
    if (!shownReplay || frameIndex < 0) return null;
    const frame = shownReplay.frames[frameIndex];
    const events = shownReplay.events.slice(0, eventCount);
    const tCut = Math.max(frame.t, eventCount ? shownReplay.events[eventCount - 1].t : 0);
    const run = chooseRun(frame.state.run, events, shownReplay.meta.flow);
    const back = lastIndexAtOrBefore(shownReplay.frames, frame.t - APP_WINDOW_MS);
    const prevFrame = frameIndex > 0 ? shownReplay.frames[Math.max(0, back)] : null;
    const prev = prevFrame && prevFrame !== frame ? { at: prevFrame.t, app: prevFrame.state.app } : null;
    return {
      state: frame.state,
      events,
      run,
      observed: observedAll.filter((o) => o.t <= tCut),
      epoch: replayEpoch(shownReplay),
      app: readApp(frame.state.app, prev, frame.t, appLimitPct(run)),
    };
  }, [shownReplay, frameIndex, eventCount, observedAll]);

  const wallNow = useNow(mode === 'live');
  const liveRun = useMemo(() => chooseRun(live.state?.run ?? null, live.events, liveFlow), [live.state, live.events, liveFlow]);
  const liveApp = useMemo(() => {
    const s = live.state ?? probe.state;
    const latest = live.appSamples[live.appSamples.length - 1];
    const at = latest?.at ?? 0;
    return readApp(s?.app ?? null, latest ? windowStart(live.appSamples, at) : null, at, appLimitPct(liveRun));
  }, [live.state, probe.state, live.appSamples, liveRun]);

  // Click a lifecycle step to jump to where it started in the replay.
  const { seek } = player;
  const replayRunId = replayCore?.run?.id ?? null;
  const starts = useMemo(() => {
    const m = new Map<string, number>();
    if (!shownReplay) return m;
    if (replayRunId) {
      for (const e of shownReplay.events) if (e.type === 'step.start' && e.step && e.run_id === replayRunId && !m.has(e.step)) m.set(e.step, e.t);
    }
    if (shownReplay.meta.flow === 'ece') {
      for (const f of shownReplay.frames) {
        if (f.state.ece?.planStatus !== 'running') continue;
        for (const st of f.state.ece.steps) {
          if (st.status !== 'pending' && !m.has(st.id)) m.set(st.id, f.t);
        }
      }
    }
    return m;
  }, [shownReplay, replayRunId]);
  const seekable = useMemo(() => new Set(starts.keys()), [starts]);
  const seekStep = useCallback(
    (id: string) => {
      const t = starts.get(id);
      if (t !== undefined) seek(t);
    },
    [starts, seek],
  );

  const view: View | null = useMemo(() => {
    if (mode === 'live') {
      return {
        mode,
        flow,
        state: live.state ?? probe.state ?? emptyState(),
        run: liveRun,
        events: live.events,
        observed: live.observed,
        now: wallNow,
        replay: null,
        app: liveApp,
        speed: 1,
      };
    }
    if (mode === 'replay' && replayCore && shownReplay) {
      return {
        mode,
        flow,
        state: replayCore.state,
        run: replayCore.run,
        events: replayCore.events,
        observed: replayCore.observed,
        now: replayCore.epoch + Math.round(player.t / 1000) * 1000,
        replay: shownReplay.meta,
        app: replayCore.app,
        seekStep,
        seekable,
        speed: player.speed,
      };
    }
    return null;
  }, [mode, flow, live, probe.state, liveRun, liveApp, wallNow, replayCore, shownReplay, player.t, player.speed, seekStep, seekable]);

  const flows: FlowTab[] = useMemo(() => {
    const names = new Set<string>(KNOWN_FLOWS);
    const detected = live.state?.detected ?? probe.state?.detected ?? {};
    for (const k of Object.keys(detected)) names.add(k);
    for (const r of replays) names.add(r.flow);
    return [...names].map((name) => ({
      name,
      live: liveAvailable && (liveFlow === name || (detected as Record<string, boolean>)[name] === true),
      replays: replays.filter((r) => r.flow === name).length,
    }));
  }, [live.state, probe.state, replays, liveAvailable, liveFlow]);

  const onFlow = useCallback(
    (f: string) => {
      if (mode === 'live' && f === liveFlow) return;
      const pick = replays.find((r) => r.flow === f);
      if (!pick && liveAvailable && liveFlow === f) {
        setChosenMode('live');
        setSelectedFlow(null);
        return;
      }
      setChosenMode('replay');
      setSelectedFlow(f);
      setReplayId(pick?.id ?? null);
    },
    [mode, liveAvailable, liveFlow, replays],
  );
  const onMode = useCallback(
    (m: Mode) => {
      setChosenMode(m);
      if (m === 'live') setSelectedFlow(null);
    },
    [],
  );
  const onReplay = useCallback(
    (id: string) => {
      if (!id) return;
      const meta = replays.find((r) => r.id === id);
      setChosenMode('replay');
      setReplayId(id);
      if (meta) setSelectedFlow(meta.flow);
    },
    [replays],
  );

  const slotFlow =
    mode === 'replay' && flow && (replaysLoaded || BUNDLED_REPLAYS.some((r) => r.flow === flow)) && !replays.some((r) => r.flow === flow)
      ? flow
      : null;
  const wide = useMediaQuery('(min-width: 1600px)');

  return (
    <MotionConfig reducedMotion="user">
      <div className="app" data-mode={mode ?? 'probing'} data-wide={wide || undefined}>
        <TopBar
          flows={flows}
          flow={flow}
          onFlow={onFlow}
          mode={mode ?? 'replay'}
          liveAvailable={liveAvailable}
          liveFlow={liveFlow}
          onMode={onMode}
          replays={replays}
          replayId={replayId}
          onReplay={onReplay}
          onProduction={() => setFlyout(true)}
        />
        {!mode ? (
          <Loading text="Asking the flow bridge for live state…" />
        ) : slotFlow ? (
          <FlowSlot flow={slotFlow} info={flowInfo(slotFlow)} liveAvailable={liveAvailable} liveFlow={liveFlow} onLive={() => onMode('live')} />
        ) : !view ? (
          <Loading text={replayError ?? (replayId ? 'Loading replay…' : 'No replay selected.')} error={!!replayError} />
        ) : (
          <ViewContext.Provider value={view}>
            <HoverProvider initial={opts.hover}>
              <StoryBand connection={mode === 'live' ? live.connection : undefined} lastUpdate={live.lastUpdate} wallNow={wallNow} />
              <main className="main">
                <Pipeline />
                <div className="stage">
                  <ActorRail />
                  <ClusterView />
                  {!wide && <TechPanel initialTab={opts.tech} />}
                </div>
                {wide && <TechPanel initialTab={opts.tech} />}
              </main>
              {mode === 'replay' && shownReplay ? (
                <Transport player={player} meta={shownReplay.meta} />
              ) : (
                <LiveStrip eventsCount={live.events.length} generatedAt={live.state?.generatedAt ?? null} flow={flow} onReplay={() => onMode('replay')} />
              )}
              <HoverCard />
              {flyout && <ProductionFlyout onClose={() => setFlyout(false)} />}
            </HoverProvider>
          </ViewContext.Provider>
        )}
        {flyout && !view && (
          <ViewContext.Provider value={{ mode: mode ?? 'replay', flow, state: emptyState(), run: null, events: [], observed: [], now: Date.now(), replay: null, app: readApp(null), speed: 1 }}>
            <ProductionFlyout onClose={() => setFlyout(false)} />
          </ViewContext.Provider>
        )}
      </div>
    </MotionConfig>
  );
}

function useMediaQuery(q: string): boolean {
  const [match, setMatch] = useState(() => typeof matchMedia !== 'undefined' && matchMedia(q).matches);
  useEffect(() => {
    const m = matchMedia(q);
    const on = () => setMatch(m.matches);
    m.addEventListener('change', on);
    return () => m.removeEventListener('change', on);
  }, [q]);
  return match;
}
