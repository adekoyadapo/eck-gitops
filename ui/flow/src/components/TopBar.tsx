import { Factory, Radio, History } from 'lucide-react';
import type { ReplayMeta } from '../contract.ts';
import { flowInfo } from '../lib/actors.ts';
import { cleanSyntheticOrigin } from '../lib/derive.ts';
import type { Mode } from '../view.ts';
import { Logo, type LogoName } from './Logo.tsx';

export interface FlowTab {
  name: string;
  live: boolean;
  replays: number;
}

const FLOW_LOGO: Record<string, LogoName> = { gitops: 'argocd', helm: 'helm', kubectl: 'kubernetes', ece: 'elastic' };

interface Props {
  flows: FlowTab[];
  flow: string | null;
  onFlow: (f: string) => void;
  mode: Mode;
  liveAvailable: boolean;
  liveFlow: string | null;
  onMode: (m: Mode) => void;
  replays: ReplayMeta[];
  replayId: string | null;
  onReplay: (id: string) => void;
  onProduction: () => void;
}

function optionLabel(r: ReplayMeta): string {
  const flow = flowInfo(r.flow).short;
  const base = r.title.toLowerCase().startsWith(flow.toLowerCase()) ? r.title : `${flow} · ${r.title}`;
  if (r.source === 'synthetic') {
    const origin = cleanSyntheticOrigin(r.origin);
    const withOrigin = origin && !base.toLowerCase().includes(origin.toLowerCase()) ? `${base} — synthetic (${origin})` : base;
    return `${withOrigin} — ${outcomeLabel(r.outcome)}`;
  }
  return `${base} — ${outcomeLabel(r.outcome)}`;
}

function outcomeLabel(o: ReplayMeta['outcome']): string {
  return o === 'ok' ? 'succeeds' : o === 'rolled-back' ? 'rolled back' : 'fails';
}

export function TopBar(p: Props) {
  const recorded = p.replays.filter((r) => r.source === 'recorded');
  const synthetic = p.replays.filter((r) => r.source === 'synthetic');
  const illustrative = p.replays.filter((r) => r.source !== 'recorded' && r.source !== 'synthetic');
  return (
    <header className="topbar">
      <div className="brand">
        <Logo name="elastic" size={30} />
        <span className="brand-word" aria-label="Elastic">
          elastic
        </span>
        <span className="brand-sep" aria-hidden="true" />
        <span className="brand-title">
          Elastic Orchestrator Flow
          <small>How ECK and ECE upgrade Elasticsearch and Kibana</small>
        </span>
      </div>

      <nav className="flowtabs" aria-label="Flow">
        {p.flows.map((f) => {
          const info = flowInfo(f.name);
          const available = f.live || f.replays > 0;
          const logo = FLOW_LOGO[f.name];
          return (
            <button
              key={f.name}
              type="button"
              className="flowtab"
              aria-pressed={p.flow === f.name}
              data-available={available || undefined}
              onClick={() => p.onFlow(f.name)}
              title={info.path || info.label}
            >
              {logo ? <Logo name={logo} size={18} /> : null}
              <span className="flowtab-name">{info.label}</span>
              <span className="flowtab-meta">
                {f.live ? (
                  <>
                    <i className="dot-live" aria-hidden="true" /> live
                  </>
                ) : f.replays > 0 ? (
                  `${f.replays} replay${f.replays > 1 ? 's' : ''}`
                ) : (
                  'not available yet'
                )}
              </span>
            </button>
          );
        })}
      </nav>

      <div className="topbar-right">
        <div className="modeswitch" role="radiogroup" aria-label="Data source">
          <button
            type="button"
            role="radio"
            aria-checked={p.mode === 'live'}
            disabled={!p.liveAvailable && p.mode !== 'live'}
            onClick={() => p.onMode('live')}
            title={p.liveAvailable ? `Follow ${flowInfo(p.liveFlow).label} live` : 'No live cluster or deployment is reachable through the bridge'}
          >
            <Radio size={15} aria-hidden="true" /> Live
          </button>
          <button type="button" role="radio" aria-checked={p.mode === 'replay'} onClick={() => p.onMode('replay')}>
            <History size={15} aria-hidden="true" /> Replay
          </button>
        </div>

        <label className="picker" data-disabled={p.mode === 'live' || undefined}>
          <span className="sr-only">Replay</span>
          <select
            value={p.mode === 'replay' ? (p.replayId ?? '') : ''}
            onChange={(e) => p.onReplay(e.target.value)}
            aria-label="Choose a replay"
          >
            {p.mode === 'live' && <option value="">Choose a replay…</option>}
            {p.mode === 'replay' && !p.replayId && <option value="">No replay for this flow</option>}
            {recorded.length > 0 && (
              <optgroup label="Recorded runs (from the bridge)">
                {recorded.map((r) => (
                  <option key={r.id} value={r.id}>
                    {optionLabel(r)}
                  </option>
                ))}
              </optgroup>
            )}
            {synthetic.length > 0 && (
              <optgroup label="Synthetic replays (simulated)">
                {synthetic.map((r) => (
                  <option key={r.id} value={r.id}>
                    {optionLabel(r)}
                  </option>
                ))}
              </optgroup>
            )}
            {illustrative.length > 0 && (
              <optgroup label="Illustrative (hand-authored)">
                {illustrative.map((r) => (
                  <option key={r.id} value={r.id}>
                    {optionLabel(r)}
                  </option>
                ))}
              </optgroup>
            )}
          </select>
        </label>

        <button type="button" className="btn-ghost" onClick={p.onProduction}>
          <Factory size={16} aria-hidden="true" /> Production view
        </button>
      </div>
    </header>
  );
}
