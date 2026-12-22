import { useEffect, useRef, useState, type KeyboardEvent, type PointerEvent } from 'react';
import { Pause, Play, RotateCcw, SkipBack, SkipForward } from 'lucide-react';
import type { ReplayMeta } from '../contract.ts';
import { SPEEDS, type Player } from '../data/useReplayPlayer.ts';
import { formatDuration } from '../lib/derive.ts';

function isTyping(target: EventTarget | null): boolean {
  const el = target as HTMLElement | null;
  return !!el && (el.tagName === 'INPUT' || el.tagName === 'SELECT' || el.tagName === 'TEXTAREA' || el.isContentEditable);
}

export function Transport({ player, meta }: { player: Player; meta: ReplayMeta }) {
  const barRef = useRef<HTMLDivElement>(null);
  const dragging = useRef(false);
  const duration = meta.durationMs;
  const pct = duration ? (player.t / duration) * 100 : 0;

  // Global shortcuts: Space play/pause, [ ] previous/next step. ←/→ work on the focused scrubber.
  useEffect(() => {
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (isTyping(e.target) || e.metaKey || e.ctrlKey || e.altKey) return;
      if (e.key === ' ' && !(e.target instanceof HTMLButtonElement)) {
        e.preventDefault();
        player.toggle();
      } else if (e.key === '[') player.prevStep();
      else if (e.key === ']') player.nextStep();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [player]);

  const seekAt = (clientX: number) => {
    const r = barRef.current?.getBoundingClientRect();
    if (!r) return;
    player.seek(((clientX - r.left) / r.width) * duration);
  };
  const onDown = (e: PointerEvent<HTMLDivElement>) => {
    dragging.current = true;
    e.currentTarget.setPointerCapture(e.pointerId);
    seekAt(e.clientX);
  };
  const onMove = (e: PointerEvent<HTMLDivElement>) => {
    if (dragging.current) seekAt(e.clientX);
  };
  const onUp = () => {
    dragging.current = false;
  };
  // Markers form one toolbar stop: Tab lands on the marker at or before the playhead, arrows move between markers.
  const markerRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const [focusIdx, setFocusIdx] = useState<number | null>(null);
  const atPlayhead = Math.max(0, player.markers.findLastIndex((m) => m.t <= player.t));
  const tabIdx = focusIdx ?? atPlayhead;
  const onMarkerKey = (e: KeyboardEvent<HTMLDivElement>) => {
    const n = player.markers.length;
    if (!n) return;
    let next: number;
    if (e.key === 'ArrowRight' || e.key === 'ArrowDown') next = Math.min(n - 1, tabIdx + 1);
    else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') next = Math.max(0, tabIdx - 1);
    else if (e.key === 'Home') next = 0;
    else if (e.key === 'End') next = n - 1;
    else return;
    e.preventDefault();
    setFocusIdx(next);
    markerRefs.current[next]?.focus();
  };

  const onKey = (e: KeyboardEvent<HTMLDivElement>) => {
    const step = e.shiftKey ? 30_000 : 5_000;
    if (e.key === 'ArrowRight') player.seek(player.t + step);
    else if (e.key === 'ArrowLeft') player.seek(player.t - step);
    else if (e.key === 'Home') player.seek(0);
    else if (e.key === 'End') player.seek(duration);
    else return;
    e.preventDefault();
  };

  return (
    <footer className="transport" aria-label="Replay controls">
      <div className="transport-buttons">
        <button type="button" className="icon-btn" onClick={player.prevStep} title="Previous step ( [ )" aria-label="Previous step">
          <SkipBack size={18} />
        </button>
        <button type="button" className="icon-btn play" onClick={player.toggle} title="Play or pause (Space)" aria-label={player.playing ? 'Pause' : player.ended ? 'Replay from start' : 'Play'}>
          {player.playing ? <Pause size={20} /> : player.ended ? <RotateCcw size={20} /> : <Play size={20} />}
        </button>
        <button type="button" className="icon-btn" onClick={player.nextStep} title="Next step ( ] )" aria-label="Next step">
          <SkipForward size={18} />
        </button>
      </div>

      <span className="transport-time">
        <b>{formatDuration(player.t)}</b> / {formatDuration(duration)}
      </span>

      <div className="scrub-wrap">
        <div
          className="scrub"
          ref={barRef}
          role="slider"
          tabIndex={0}
          aria-label="Replay position"
          aria-valuemin={0}
          aria-valuemax={Math.round(duration / 1000)}
          aria-valuenow={Math.round(player.t / 1000)}
          aria-valuetext={`${formatDuration(player.t)} of ${formatDuration(duration)}`}
          onPointerDown={onDown}
          onPointerMove={onMove}
          onPointerUp={onUp}
          onPointerCancel={onUp}
          onKeyDown={onKey}
        >
          <div className="scrub-track">
            <div className="scrub-fill" style={{ width: `${pct}%` }} />
          </div>
          <div className="scrub-thumb" style={{ left: `${pct}%` }} />
        </div>
        <div className="markers" role="toolbar" aria-label="Step markers: arrow keys move, Enter jumps" onKeyDown={onMarkerKey} onBlur={() => setFocusIdx(null)}>
          {player.markers.map((m, i) => (
            <button
              type="button"
              key={`${m.run}-${m.step}-${m.kind}-${i}`}
              ref={(el) => {
                markerRefs.current[i] = el;
              }}
              className="marker"
              data-kind={m.kind}
              data-past={m.t <= player.t || undefined}
              style={{ left: `${duration ? (m.t / duration) * 100 : 0}%` }}
              title={`${formatDuration(m.t)} · ${m.kind === 'start' ? m.title : m.kind === 'end' ? 'Run finished' : `${m.title} ${m.kind}`}`}
              aria-label={`${formatDuration(m.t)}: ${m.kind === 'end' ? 'run finished' : m.title}${m.kind !== 'start' && m.kind !== 'end' ? ` (${m.kind})` : ''}`}
              tabIndex={i === tabIdx ? 0 : -1}
              onFocus={() => setFocusIdx(i)}
              onClick={() => player.seek(m.t)}
            />
          ))}
        </div>
      </div>

      <div className="speed" role="radiogroup" aria-label="Playback speed">
        {SPEEDS.map((s) => (
          <button type="button" role="radio" key={s} aria-checked={player.speed === s} onClick={() => player.setSpeed(s)}>
            {s}×
          </button>
        ))}
      </div>
    </footer>
  );
}

export function LiveStrip({ eventsCount, generatedAt, flow, onReplay }: { eventsCount: number; generatedAt: string | null; flow?: string | null; onReplay: () => void }) {
  const targetLabel = flow === 'ece' ? 'ECE deployment' : 'cluster';
  return (
    <footer className="transport live" aria-label="Live status">
      <span className="live-strip-main">
        <i className="dot-live" aria-hidden="true" /> Following the {targetLabel} live
      </span>
      <span className="muted">
        {eventsCount} step event{eventsCount === 1 ? '' : 's'} received
        {generatedAt ? ` · state from ${new Date(generatedAt).toLocaleTimeString()}` : ''}
      </span>
      <span className="spacer" />
      <button type="button" className="btn-ghost" onClick={onReplay}>
        Watch a replay instead
      </button>
    </footer>
  );
}
