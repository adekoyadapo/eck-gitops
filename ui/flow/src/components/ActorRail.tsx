import { useLayoutEffect, useMemo, useRef, useState } from 'react';
import { motion, useReducedMotion } from 'motion/react';
import type { Actor, FlowState, RunState } from '../contract.ts';
import { actorLabel, railActors } from '../lib/actors.ts';
import { deliveryKind, focusActor } from '../lib/derive.ts';
import { useView } from '../view.ts';
import { useHover } from './hover.tsx';
import { ActorMark, hasLogo } from './Logo.tsx';

function actorsFor(run: RunState | null, state: FlowState, flow: string | null): Actor[] {
  if (run) {
    const list: (Actor | null)[] = [];
    for (const s of run.steps) {
      list.push(s.actor);
      for (const n of s.notes) list.push(n.actor ?? null);
    }
    return railActors(list);
  }
  const guess: Actor[] = ['make', 'kubernetes', 'eck-operator', 'elasticsearch'];
  // A Helm release on the GitOps cluster does not put Helm on its delivery route.
  const delivery = deliveryKind({ flow, state });
  if (delivery === 'argocd') guess.push('git', 'gitea', 'argocd');
  if (delivery === 'helm') guess.push('helm');
  if (state.kibana) guess.push('kibana');
  return railActors(guess);
}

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
  const actors = useMemo(() => actorsFor(run, state, flow), [run, state, flow]);
  const focus = useMemo(() => focusActor(run, events), [run, events]);
  const visited = useMemo(() => {
    const v = new Set<Actor>();
    if (!run) return v;
    v.add('engineer');
    for (const s of run.steps) {
      if (s.status !== 'pending' && s.actor) v.add(s.actor);
      for (const n of s.notes) if (n.actor) v.add(n.actor);
    }
    return v;
  }, [run]);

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
  const reached = toX ?? (run && run.status !== 'running' ? last : first);

  return (
    <section className="rail" aria-label="Request path">
      <header className="rail-head">
        <h2>Request path</h2>
        {focus ? (
          <p className="rail-now" aria-live="polite">
            <b>{focus.from ? `${actorLabel(focus.from)} → ${actorLabel(focus.actor)}` : actorLabel(focus.actor)}</b>
            <span>{focus.label}</span>
          </p>
        ) : (
          <p className="rail-now">
            <span>{run ? (run.status === 'running' ? 'Waiting for the next step' : 'Run finished') : 'Idle'}</span>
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
