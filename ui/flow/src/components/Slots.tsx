import { Construction, LoaderCircle, TriangleAlert } from 'lucide-react';
import type { FlowInfo } from '../lib/actors.ts';

export function Loading({ text, error }: { text: string; error?: boolean }) {
  return (
    <div className="slot" role="status">
      {error ? <TriangleAlert size={28} aria-hidden="true" /> : <LoaderCircle size={28} className="spin" aria-hidden="true" />}
      <p>{text}</p>
    </div>
  );
}

/** A flow that is known (by name, from data) but has neither a live cluster nor a replay. */
export function FlowSlot({ flow, info, liveAvailable, liveFlow, onLive }: { flow: string; info: FlowInfo; liveAvailable: boolean; liveFlow: string | null; onLive: () => void }) {
  const targetNoun = flow === 'ece' ? 'deployment' : 'cluster';
  const liveNoun = liveFlow === 'ece' ? 'deployment' : 'cluster';
  return (
    <div className="slot slot-flow" role="status">
      <Construction size={36} aria-hidden="true" />
      <h2>{info.label}: not available yet</h2>
      <p>
        There is no running <code>{flow}</code> {targetNoun} and no <code>{flow}</code> replay.
        {info.path && (
          <>
            {' '}
            This flow will show <b>{info.path}</b>.
          </>
        )}
      </p>
      <p className="muted">
        It appears here as soon as the bridge reports <code>detected.{flow}</code> or lists a replay with <code>flow: "{flow}"</code>.
      </p>
      {liveAvailable && liveFlow && (
        <button type="button" className="btn" onClick={onLive}>
          Watch the live {liveFlow} {liveNoun} instead
        </button>
      )}
    </div>
  );
}
