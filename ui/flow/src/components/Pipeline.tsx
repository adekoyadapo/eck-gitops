import { memo, useEffect, useMemo, useRef } from 'react';
import { Check, CircleDashed, LoaderCircle, Minus, RotateCcw, X } from 'lucide-react';
import type { FlowEvent, RunState, StepState } from '../contract.ts';
import { actorLabel, isEceFlow } from '../lib/actors.ts';
import { formatDuration, ms } from '../lib/derive.ts';
import { deriveEceView, type EceViewStep } from '../lib/ece.ts';
import { isObj } from '../lib/parse.ts';
import { failedStep, stepTotals } from '../lib/run.ts';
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
  onSeek?: (id: string) => void;
}

const StepRow = memo(function StepRow({ step: s, index, unplanned, current, now, runStart, onSeek }: RowProps) {
  const hover = useHover(`step:${s.id}`);
  const start = ms(s.startedAt);
  const end = ms(s.endedAt);
  const dur = start !== null ? (end ?? now) - start : null;
  const at = start !== null && runStart !== null ? `+${formatDuration(start - runStart)}` : null;
  const lastNote = s.notes.length ? s.notes[s.notes.length - 1] : null;
  const showCmd = !!s.command && s.status !== 'pending';
  const detail = s.status === 'running' && lastNote ? lastNote.detail : s.detail;
  const expected = s.status === 'failed' && s.expect === 'failed';
  const statusText = expected ? 'Failed, as planned' : STATUS_TEXT[s.status];
  return (
    <li
      className="step"
      data-status={s.status}
      data-current={current || undefined}
      data-unplanned={unplanned || undefined}
      aria-current={current ? 'step' : undefined}
      data-expected={expected || undefined}
      aria-label={`Step ${index + 1}: ${s.title}. ${statusText}. ${actorLabel(s.actor)}.`}
      {...hover}
    >
      <span className="step-rail" aria-hidden="true">
        <span className="step-dot">
          <ActorMark actor={s.actor} size={16} />
        </span>
      </span>
      <div className="step-body">
        <div className="step-top">
          {onSeek ? (
            <button type="button" className="step-title step-seek" onClick={() => onSeek(s.id)} title="Jump to where this step started">
              {s.title}
            </button>
          ) : (
            <span className="step-title">{s.title}</span>
          )}
          <span className="step-status" data-status={s.status} data-expected={expected || undefined}>
            <StatusIcon status={s.status} />
            <span>{statusText}</span>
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

const EceStepRow = memo(function EceStepRow({ step: s, index, current, onSeek }: { step: EceViewStep; index: number; current: boolean; onSeek?: (id: string) => void }) {
  const hover = useHover(`step:${s.id}`);
  const statusText = STATUS_TEXT[s.status];
  return (
    <li
      className="step"
      data-status={s.status}
      data-current={current || undefined}
      aria-current={current ? 'step' : undefined}
      aria-label={`Step ${index + 1}: ${s.label} (${s.rawId}). ${statusText}. ${actorLabel(s.actor)}.`}
      title={s.tooltip}
      {...hover}
    >
      <span className="step-rail" aria-hidden="true">
        <span className="step-dot">
          <ActorMark actor={s.actor} size={16} />
        </span>
      </span>
      <div className="step-body">
        <div className="step-top">
          {onSeek ? (
            <button type="button" className="step-title step-seek" onClick={() => onSeek(s.id)} title={s.tooltip}>
              {s.label}
            </button>
          ) : (
            <span className="step-title" title={s.tooltip}>
              {s.label}
            </span>
          )}
          <span className="step-status" data-status={s.status}>
            <StatusIcon status={s.status} />
            <span>{statusText}</span>
          </span>
        </div>
        <div className="step-meta">
          <span>{actorLabel(s.actor)}</span>
          <span className="step-target">→ {s.resource}</span>
          <code className="step-rawid" title={`Raw step_id: ${s.rawId}`}>
            {s.rawId}
          </code>
          {!s.known && <span className="step-tag">unlisted id</span>}
          {s.stage && s.status === 'running' && <span className="step-time">{s.stage}</span>}
          {s.durationMs !== null && s.status !== 'pending' && s.status !== 'skipped' && (
            <span className="step-time">{formatDuration(s.durationMs)}</span>
          )}
        </div>
        {s.command && s.status !== 'pending' && (
          <code className="step-cmd" title={s.command}>
            <span aria-hidden="true">$ </span>
            {s.command}
          </code>
        )}
        {s.detail && <p className="step-detail">{s.detail}</p>}
      </div>
    </li>
  );
});

export function Pipeline() {
  const { flow, state, run, events, now, seekStep, seekable } = useView();
  const listRef = useRef<HTMLOListElement>(null);
  const eceMode = isEceFlow(flow, state, run);
  const ece = useMemo(() => (eceMode ? deriveEceView(state, run, now) : null), [eceMode, state, run, now]);
  const planned = useMemo(() => (run ? planIds(run, events) : null), [run, events]);
  const current = eceMode
    ? (ece?.steps.find((s) => s.status === 'running')?.id ?? run?.currentStep ?? null)
    : (run?.currentStep ?? null);
  const focusId = eceMode
    ? (current ?? ece?.steps.find((s) => s.status === 'failed')?.id ?? null)
    : (current ?? (run ? (failedStep(run)?.id ?? [...run.steps].reverse().find((s) => s.status === 'failed')?.id ?? null) : null));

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

  if (eceMode && ece) {
    const doneCount = ece.steps.filter((s) => s.status === 'ok').length;
    const runningCount = ece.steps.filter((s) => s.status === 'running').length;
    const failedCount = ece.steps.filter((s) => s.status === 'failed').length;
    const pendingCount = ece.steps.filter((s) => s.status === 'pending').length;
    return (
      <section className="panel pipeline" aria-label="Plan steps">
        <header className="panel-head">
          <h2>Plan steps</h2>
          {ece.steps.length > 0 && (
            <span className="panel-sub step-totals">
              <b data-k="passed">{doneCount} done</b>
              {runningCount > 0 && <b>{runningCount} running</b>}
              {failedCount > 0 && <b data-k="failed">{failedCount} failed</b>}
              {pendingCount > 0 && <span>{pendingCount} pending</span>}
              <span>of {ece.steps.length}</span>
            </span>
          )}
        </header>
        {ece.steps.length === 0 ? (
          <div className="empty">
            <p>No active plan steps.</p>
            <small>When an ECE deployment plan change runs, each plan_attempt_log step appears here with live status.</small>
          </div>
        ) : (
          <ol className="steps" ref={listRef}>
            {ece.steps.map((s, i) => (
              <EceStepRow
                key={`${s.resource}:${s.id}:${i}`}
                step={s}
                index={i}
                current={s.id === current}
                onSeek={seekStep && seekable?.has(s.id) ? seekStep : undefined}
              />
            ))}
          </ol>
        )}
      </section>
    );
  }

  const totals = run ? stepTotals(run) : null;
  const runStart = ms(run?.startedAt);
  return (
    <section className="panel pipeline" aria-label="Lifecycle">
      <header className="panel-head">
        <h2>Lifecycle</h2>
        {totals && (
          <span className="panel-sub step-totals" aria-label={totalsText(totals)}>
            <b data-k="passed">{totals.passed} passed</b>
            {totals.failed > 0 && <b data-k="failed">{totals.failed} failed</b>}
            {totals.expectedFailed > 0 && <b data-k="expected">{totals.expectedFailed} failed as planned</b>}
            {totals.rolledBack > 0 && <b data-k="rolled-back">{totals.rolledBack} rolled back</b>}
            {totals.skipped > 0 && <b data-k="skipped">{totals.skipped} skipped</b>}
            <span>of {totals.total}</span>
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
              onSeek={seekStep && seekable?.has(s.id) ? seekStep : undefined}
            />
          ))}
        </ol>
      )}
    </section>
  );
}

function totalsText(t: ReturnType<typeof stepTotals>): string {
  const bits = [`${t.passed} passed`];
  if (t.failed) bits.push(`${t.failed} failed`);
  if (t.expectedFailed) bits.push(`${t.expectedFailed} failed as planned`);
  if (t.rolledBack) bits.push(`${t.rolledBack} rolled back`);
  if (t.skipped) bits.push(`${t.skipped} skipped`);
  return `${bits.join(', ')}, of ${t.total} steps`;
}
