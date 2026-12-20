import type { ReactNode } from 'react';
import type { Tone } from '../lib/derive.ts';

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
