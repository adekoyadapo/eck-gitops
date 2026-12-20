import { memo, useEffect, useMemo, useRef } from 'react';
import { Check, CircleDashed, LoaderCircle, Minus, RotateCcw, X } from 'lucide-react';
import type { FlowEvent, RunState, StepState } from '../contract.ts';
import { actorLabel } from '../lib/actors.ts';
import { formatDuration, ms } from '../lib/derive.ts';
import { isObj } from '../lib/parse.ts';
import { useView } from '../view.ts';
import { useHover } from './hover.tsx';
import { ActorMark } from './Logo.tsx';

function StatusIcon({ status }: { status: StepState['status'] }) {
  const p = { size: 15, strokeWidth: 2.25, 'aria-hidden': true } as const;
  switch (status) {
    case 'ok':
      return <Check {...p} />;
    case 'failed':
      return <X {...p} />;
    case 'rolled-back':
      return <RotateCcw {...p} />;
    case 'skipped':
      return <Minus {...p} />;
    case 'running':
      return <LoaderCircle {...p} className="spin" />;
    default:
      return <CircleDashed {...p} />;
  }
}

const STATUS_TEXT: Record<StepState['status'], string> = {
  pending: 'Pending',
  running: 'Running',
  ok: 'Done',
  failed: 'Failed',
  skipped: 'Skipped',
  'rolled-back': 'Rolled back',
};

function planIds(run: RunState, events: readonly FlowEvent[]): Set<string> | null {
  for (let i = events.length - 1; i >= 0; i--) {
    const e = events[i];
    if (e.type === 'run.start' && e.run_id === run.id) {
      const plan = isObj(e.data) && Array.isArray(e.data.plan) ? e.data.plan : null;
      if (!plan) return null;
      return new Set(plan.filter(isObj).map((p) => String(p.id)));
    }
  }
  return null;
}

interface RowProps {
  step: StepState;
  index: number;
  unplanned: boolean;
  current: boolean;
  now: number;
  runStart: number | null;
}

const StepRow = memo(function StepRow({ step: s, index, unplanned, current, now, runStart }: RowProps) {
  const hover = useHover(`step:${s.id}`);
  const start = ms(s.startedAt);
  const end = ms(s.endedAt);
  const dur = start !== null ? (end ?? now) - start : null;
  const at = start !== null && runStart !== null ? `+${formatDuration(start - runStart)}` : null;
  const lastNote = s.notes.length ? s.notes[s.notes.length - 1] : null;
  const showCmd = !!s.command && s.status !== 'pending';
  const detail = s.status === 'running' && lastNote ? lastNote.detail : s.detail;
  return (
    <li
      className="step"
      data-status={s.status}
      data-current={current || undefined}
      data-unplanned={unplanned || undefined}
      aria-current={current ? 'step' : undefined}
      aria-label={`Step ${index + 1}: ${s.title}. ${STATUS_TEXT[s.status]}. ${actorLabel(s.actor)}.`}
      {...hover}
    >
      <span className="step-rail" aria-hidden="true">
        <span className="step-dot">
          <ActorMark actor={s.actor} size={16} />
        </span>
      </span>
      <div className="step-body">
        <div className="step-top">
          <span className="step-title">{s.title}</span>
          <span className="step-status" data-status={s.status}>
            <StatusIcon status={s.status} />
            <span>{STATUS_TEXT[s.status]}</span>
          </span>
        </div>
        <div className="step-meta">
          <span>{actorLabel(s.actor)}</span>
          {s.target && <span className="step-target">→ {s.target}</span>}
          {unplanned && <span className="step-tag">unplanned</span>}
          {at && <span className="step-time">{at}</span>}
          {dur !== null && s.status !== 'skipped' && <span className="step-time">{formatDuration(dur)}</span>}
        </div>
        {showCmd && (
          <code className="step-cmd" title={s.command}>
            <span aria-hidden="true">$ </span>
            {s.command}
          </code>
        )}
        {detail && <p className="step-detail">{detail}</p>}
      </div>
    </li>
  );
});

export function Pipeline() {
  const { run, events, now } = useView();
  const listRef = useRef<HTMLOListElement>(null);
  const planned = useMemo(() => (run ? planIds(run, events) : null), [run, events]);
  const current = run?.currentStep ?? null;
  const focusId = current ?? (run ? ([...run.steps].reverse().find((s) => s.status === 'failed')?.id ?? null) : null);

  useEffect(() => {
    const list = listRef.current;
    if (!list || !focusId) return;
    const el = list.querySelector<HTMLElement>(`[data-hover-id="step:${CSS.escape(focusId)}"]`);
    if (!el) return;
    const top = el.offsetTop - list.offsetTop;
    const want = top - list.clientHeight / 3;
    if (top < list.scrollTop || top + el.offsetHeight > list.scrollTop + list.clientHeight) {
      list.scrollTo({ top: Math.max(0, want), behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
    }
  }, [focusId]);

  const done = run ? run.steps.filter((s) => s.status === 'ok' || s.status === 'skipped' || s.status === 'rolled-back').length : 0;
  const runStart = ms(run?.startedAt);
  return (
    <section className="panel pipeline" aria-label="Lifecycle">
      <header className="panel-head">
        <h2>Lifecycle</h2>
        {run && (
          <span className="panel-sub">
            {done} of {run.steps.length} steps · from the run's plan
          </span>
        )}
      </header>
      {!run ? (
        <div className="empty">
          <p>No run yet.</p>
          <small>When a make workflow starts an upgrade, its plan appears here step by step.</small>
        </div>
      ) : (
        <ol className="steps" ref={listRef}>
          {run.steps.map((s, i) => (
            <StepRow
              key={s.id}
              step={s}
              index={i}
              unplanned={!!planned && !planned.has(s.id)}
              current={s.id === current}
              now={s.status === 'running' ? now : 0}
              runStart={runStart}
            />
          ))}
        </ol>
      )}
    </section>
  );
}
