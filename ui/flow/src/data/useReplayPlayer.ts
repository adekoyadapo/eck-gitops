import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { Replay } from '../contract.ts';
import { advance, clampTime, nextMarkerTime, prevMarkerTime, stepMarkers, type StepMarker } from '../lib/replay.ts';

/** At 2× one node restart of the recorded runs (about 95 s) takes under a minute to watch. */
export const SPEEDS = [1, 2, 4, 8, 16] as const;
export const DEFAULT_SPEED = 2;

function prefersReducedMotion(): boolean {
  return typeof matchMedia !== 'undefined' && matchMedia('(prefers-reduced-motion: reduce)').matches;
}

export interface Player {
  t: number;
  playing: boolean;
  speed: number;
  ended: boolean;
  markers: StepMarker[];
  play: () => void;
  pause: () => void;
  toggle: () => void;
  seek: (t: number) => void;
  setSpeed: (s: number) => void;
  nextStep: () => void;
  prevStep: () => void;
}

/** How often the clock is pushed into React. The scrubber eases between ticks with CSS. */
const TICK_MS = 80;

export function useReplayPlayer(replay: Replay | null, opts: { t?: number; speed?: number; paused?: boolean }): Player {
  const [t, setT] = useState(() => opts.t ?? 0);
  // With reduced motion nothing moves until the viewer presses play.
  const [playing, setPlaying] = useState(() => !opts.paused && !prefersReducedMotion());
  const [speed, setSpeedState] = useState(() => (opts.speed && (SPEEDS as readonly number[]).includes(opts.speed) ? opts.speed : DEFAULT_SPEED));
  const tRef = useRef(t);
  const duration = replay?.meta.durationMs ?? 0;
  const markers = useMemo(() => (replay ? stepMarkers(replay) : []), [replay]);

  const seek = useCallback(
    (to: number) => {
      const v = replay ? clampTime(replay, to) : 0;
      tRef.current = v;
      setT(v);
    },
    [replay],
  );

  // A new replay starts from the requested time (or the beginning).
  const lastId = useRef<string | null>(null);
  useEffect(() => {
    if (!replay || replay.meta.id === lastId.current) return;
    const first = lastId.current === null;
    lastId.current = replay.meta.id;
    const start = first && opts.t !== undefined ? clampTime(replay, opts.t) : 0;
    tRef.current = start;
    setT(start);
    if (!first) setPlaying(!prefersReducedMotion());
  }, [replay, opts.t]);

  useEffect(() => {
    if (!playing || !replay) return;
    let raf = 0;
    let last = performance.now();
    let lastPush = last;
    const loop = (now: number) => {
      const { t: next, ended } = advance(tRef.current, now - last, speed, duration);
      last = now;
      tRef.current = next;
      if (ended || now - lastPush >= TICK_MS) {
        lastPush = now;
        setT(next);
      }
      if (ended) {
        setPlaying(false);
        return;
      }
      raf = requestAnimationFrame(loop);
    };
    raf = requestAnimationFrame(loop);
    return () => cancelAnimationFrame(raf);
  }, [playing, replay, speed, duration]);

  const ended = duration > 0 && t >= duration;
  const play = useCallback(() => {
    if (tRef.current >= duration) seek(0);
    setPlaying(true);
  }, [duration, seek]);
  const pause = useCallback(() => setPlaying(false), []);
  const toggle = useCallback(() => (playing ? pause() : play()), [playing, pause, play]);
  const nextStep = useCallback(() => {
    const n = nextMarkerTime(markers, tRef.current);
    seek(n ?? duration);
  }, [markers, seek, duration]);
  const prevStep = useCallback(() => {
    const p = prevMarkerTime(markers, tRef.current);
    seek(p ?? 0);
  }, [markers, seek]);

  return { t, playing, speed, ended, markers, play, pause, toggle, seek, setSpeed: setSpeedState, nextStep, prevStep };
}
