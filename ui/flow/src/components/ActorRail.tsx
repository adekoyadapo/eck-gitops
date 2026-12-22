import { useLayoutEffect, useMemo, useRef, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import type { Actor } from '../contract.ts';
import { actorLabel, actorsForFlow, isEceFlow, normalizeEceActor } from '../lib/actors.ts';
import { deliveryKind, focusActor } from '../lib/derive.ts';
import { focusEceActor } from '../lib/ece.ts';
import { useView } from '../view.ts';
import { useHover } from './hover.tsx';
import { ActorMark, hasLogo } from './Logo.tsx';

function Station({ actor, active, visited, register }: { actor: Actor; active: boolean; visited: boolean; register: (a: Actor, el: HTMLElement | null) => void }) {
  const hover = useHover(`actor:${actor}`);
  return (
    <li className="station" data-active={active || undefined} data-visited={visited || undefined} ref={(el) => register(actor, el)} {...hover}>
      <span className="station-disc" data-logo={hasLogo(actor) || undefined}>
        <ActorMark actor={actor} size={22} />
      </span>
      <span className="station-label">{actorLabel(actor)}</span>
    </li>
  );
}

export function ActorRail() {
  const { run, events, state, flow } = useView();
  const reduce = useReducedMotion();
  const ece = isEceFlow(flow, state, run);
  const delivery = deliveryKind({ flow, state });
  const actors = useMemo(() => actorsForFlow(run, state, flow, delivery), [run, state, flow, delivery]);
  const focus = useMemo(
    () => (ece ? focusEceActor(state, run, events) : focusActor(run, events, flow)),
    [ece, state, run, events, flow],
  );
  const visited = useMemo(() => {
    const v = new Set<Actor>();
    if (ece) {
      const eceState = state.ece;
      if (!run && (!eceState || (eceState.planStatus === 'idle' && eceState.steps.length === 0))) return v;
      v.add('engineer');
      v.add('ece-api');
      for (const s of eceState?.steps ?? []) {
        if (s.status !== 'pending') v.add(s.actor);
      }
      if (run) {
        for (const s of run.steps) {
          const act = normalizeEceActor(s.actor);
          if (s.status !== 'pending' && act) v.add(act);
        }
      }
      return v;
    }
    if (!run) return v;
    v.add('engineer');
    for (const s of run.steps) {
      if (s.status !== 'pending' && s.actor) v.add(s.actor);
      for (const n of s.notes) if (n.actor) v.add(n.actor);
    }
    return v;
  }, [ece, state.ece, run]);

  const els = useRef(new Map<Actor, HTMLElement>());
  const trackRef = useRef<HTMLOListElement>(null);
  const [xs, setXs] = useState<Record<string, number>>({});
  const register = (a: Actor, el: HTMLElement | null) => {
    if (el) els.current.set(a, el);
    else els.current.delete(a);
  };

  useLayoutEffect(() => {
    const track = trackRef.current;
    if (!track) return;
    const measure = () => {
      const base = track.getBoundingClientRect().left;
      const next: Record<string, number> = {};
      for (const [a, el] of els.current) {
        const disc = el.querySelector('.station-disc') ?? el;
        const r = disc.getBoundingClientRect();
        next[a] = r.left - base + r.width / 2;
      }
      setXs((prev) => (JSON.stringify(prev) === JSON.stringify(next) ? prev : next));
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(track);
    return () => ro.disconnect();
  }, [actors]);

  const first = actors.length ? xs[actors[0]] : undefined;
  const last = actors.length ? xs[actors[actors.length - 1]] : undefined;
  const toX = focus ? xs[focus.actor] : undefined;
  const fromX = focus?.from ? xs[focus.from] : undefined;
  const eceDone = ece && state.ece && state.ece.planStatus !== 'idle' && state.ece.planStatus !== 'running';
  const reached = toX ?? ((run && run.status !== 'running') || eceDone ? last : first);

  return (
    <section className="rail" aria-label="Request path">
      <header className="rail-head">
        <h2>Request path</h2>
        {ece && <span className="rail-trigger">Trigger: Engineer → API/UI</span>}
        {focus ? (
          <p className="rail-now" aria-live="polite">
            <b>{focus.from ? `${actorLabel(focus.from)} → ${actorLabel(focus.actor)}` : actorLabel(focus.actor)}</b>
            <span>{focus.label}</span>
          </p>
        ) : (
          <p className="rail-now">
            <span>
              {ece
                ? state.ece && state.ece.planStatus !== 'idle'
                  ? state.ece.planStatus === 'running'
                    ? 'Waiting for next plan step'
                    : `Plan ${state.ece.planStatus}`
                  : 'Idle'
                : run
                  ? run.status === 'running'
                    ? 'Waiting for the next step'
                    : 'Run finished'
                  : 'Idle'}
            </span>
          </p>
        )}
      </header>
      <div className="rail-track-wrap">
        <svg className="rail-line" aria-hidden="true">
          {first !== undefined && last !== undefined && <line x1={first} x2={last} y1="50%" y2="50%" className="rail-line-base" />}
          {first !== undefined && reached !== undefined && <line x1={first} x2={reached} y1="50%" y2="50%" className="rail-line-done" />}
        </svg>
        {focus && toX !== undefined && (
          <motion.span
            key={focus.key}
            className="packet"
            aria-hidden="true"
            initial={{ x: reduce || fromX === undefined ? toX : fromX, opacity: reduce ? 1 : 0.4, scale: 0.6 }}
            animate={{ x: toX, opacity: 1, scale: 1 }}
            transition={{ duration: reduce ? 0 : Math.min(1.1, 0.35 + Math.abs(toX - (fromX ?? toX)) / 900), ease: [0.3, 0.7, 0.2, 1] }}
          />
        )}
        <ol className="rail-track" ref={trackRef}>
          {actors.map((a) => (
            <Station key={a} actor={a} active={focus?.actor === a} visited={visited.has(a)} register={register} />
          ))}
        </ol>
      </div>
    </section>
  );
}
