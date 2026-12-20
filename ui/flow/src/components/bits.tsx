import type { ReactNode } from 'react';
import type { Tone } from '../lib/derive.ts';
import { NO_WAIT_TEXT, PREDICATES, type WaitReason } from '../lib/explain.ts';

export function StatusPill({ tone, children, title }: { tone: Tone; children: ReactNode; title?: string }) {
  return (
    <span className="pill" data-tone={tone} title={title}>
      <i aria-hidden="true" />
      {children}
    </span>
  );
}

export function VersionChip({ version, target, title }: { version: string | null | undefined; target?: boolean; title?: string }) {
  return (
    <span className="vchip" data-target={target || undefined} title={title}>
      {version ?? '—'}
    </span>
  );
}

/**
 * Waits as reported: each operator queue entry keeps its own status, message
 * and exact predicate name. `compact` shows one line per entry.
 */
export function WaitList({ waits, compact, max }: { waits: WaitReason[]; compact?: boolean; max?: number }) {
  if (waits.length === 0) {
    return (
      <p className="muted waits-none">
        {NO_WAIT_TEXT}
        {!compact && <small> The operator lists no node in its upgrade queue and no Pod is stuck.</small>}
      </p>
    );
  }
  const shown = max && waits.length > max ? waits.slice(0, max) : waits;
  return (
    <ul className="waits" data-compact={compact || undefined}>
      {shown.map((w, i) => (
        <li key={`${w.kind}-${w.text}-${i}`} data-tone={w.tone} data-kind={w.kind}>
          <span className="wait-main">
            <b>{w.text}</b>
            {w.status && <span className="wait-status">{w.status}</span>}
          </span>
          {w.predicate && (
            <code className="wait-pred" title={PREDICATES[w.predicate] ?? 'Predicate reported by the operator'}>
              {w.predicate}
            </code>
          )}
          {!compact && w.detail && <small className="wait-detail">{w.detail}</small>}
          {!compact && w.predicate && PREDICATES[w.predicate] && <small className="wait-why">{PREDICATES[w.predicate]}</small>}
        </li>
      ))}
      {shown.length < waits.length && <li className="waits-more">+{waits.length - shown.length} more (hover for all)</li>}
    </ul>
  );
}
