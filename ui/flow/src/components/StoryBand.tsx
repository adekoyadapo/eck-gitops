import { AnimatePresence, motion } from 'motion/react';
import { Activity, Clock3, HeartPulse, Layers, ShieldCheck } from 'lucide-react';
import type { ReactNode } from 'react';
import type { Connection } from '../data/useLive.ts';
import { flowInfo } from '../lib/actors.ts';
import {
  focusCluster,
  formatAgo,
  formatDuration,
  healthTone,
  narrate,
  nodeProgress,
  readSnapshot,
  runElapsed,
  type Tone,
} from '../lib/derive.ts';
import { useView } from '../view.ts';

export function ModeBadge({ connection, lastUpdate, now }: { connection?: Connection; lastUpdate?: number | null; now: number }) {
  const view = useView();
  if (view.mode === 'live') {
    const sub =
      connection === 'stream'
        ? 'streaming from the bridge'
        : connection === 'polling'
          ? 'polling the bridge'
          : connection === 'lost'
            ? 'bridge not answering'
            : 'connecting…';
    return (
      <div className="modebadge" data-mode="live" data-conn={connection} role="status">
        <span className="modebadge-main">
          <i className="dot-live" aria-hidden="true" /> Live
        </span>
        <small>
          {sub}
          {lastUpdate ? ` · ${formatAgo(now - lastUpdate)}` : ''}
        </small>
      </div>
    );
  }
  const meta = view.replay;
  const src = meta?.source ?? 'illustrative';
  const sub =
    src === 'recorded'
      ? `recorded run ${meta?.basedOn ?? ''} · ${meta?.recordedAt.slice(0, 10) ?? ''}`
      : meta?.basedOn
        ? `real step events · cluster simulated`
        : meta?.title.startsWith('Hypothetical')
          ? 'hypothetical · not a real run'
          : 'illustrative · not a real run';
  return (
    <div className="modebadge" data-mode="replay" data-source={meta?.basedOn && src !== 'recorded' ? 'based-on' : src} role="status" title={[meta?.basedOn ? `Step events from run ${meta.basedOn} of the Helm path.` : '', meta?.note ?? ''].filter(Boolean).join(' ') || undefined}>
      <span className="modebadge-main">Replay</span>
      <small>{sub}</small>
    </div>
  );
}

function Kpi({ icon, label, value, sub, tone, children }: { icon: ReactNode; label: string; value: ReactNode; sub?: ReactNode; tone?: Tone; children?: ReactNode }) {
  return (
    <div className="kpi" data-tone={tone}>
      <span className="kpi-label">
        {icon}
        {label}
      </span>
      <span className="kpi-value">{value}</span>
      {sub && (
        <span className="kpi-sub" title={typeof sub === 'string' ? sub : undefined}>
          {sub}
        </span>
      )}
      {children}
    </div>
  );
}

export function StoryBand({ connection, lastUpdate, wallNow }: { connection?: Connection; lastUpdate?: number | null; wallNow: number }) {
  const view = useView();
  const { state, run, now } = view;
  const es = focusCluster(state, run);
  const prog = es ? nodeProgress(es, run) : null;
  const app = view.app;
  const n = narrate(state, run, view.mode, app);
  // At high speed the line changes faster than a fade could finish.
  const fade = view.speed >= 8 ? 0 : 0.2;
  const progLabel = !prog ? 'Nodes' : prog.kind === 'ready' ? 'Nodes ready' : prog.kind === 'restored' ? 'Nodes restored' : 'Nodes on target';
  const snap = readSnapshot(state, run, now);
  const elapsed = runElapsed(run, now);
  const kind = run?.kind ? run.kind[0].toUpperCase() + run.kind.slice(1) : null;
  const flowLabel = flowInfo(run?.flow ?? view.flow).label;

  return (
    <section className="story" aria-label="Summary">
      <ModeBadge connection={connection} lastUpdate={lastUpdate} now={wallNow} />
      <div className="story-main">
        <div className="story-kicker">
          <span>{flowLabel}</span>
          {kind && <span>{kind}</span>}
          {run?.from && run?.to && (
            <span className="story-versions">
              {run.from} <b aria-label="to">→</b> {run.to}
            </span>
          )}
          {run && <span className="story-runid" title="Run ID">{run.id}</span>}
          {run && run.status !== 'running' && <span className="story-outcome" data-status={run.status}>{run.status === 'ok' ? 'finished' : run.status}</span>}
        </div>
        <div className="story-now" aria-live="polite">
          <AnimatePresence mode="popLayout" initial={false}>
            <motion.p
              key={n.text}
              title={n.text}
              data-tone={n.tone}
              initial={fade ? { opacity: 0, y: 8 } : false}
              animate={{ opacity: 1, y: 0 }}
              exit={fade ? { opacity: 0, y: -8 } : { opacity: 0, transition: { duration: 0 } }}
              transition={{ duration: fade, ease: 'easeOut' }}
            >
              {n.text}
            </motion.p>
          </AnimatePresence>
        </div>
      </div>
      <div className="kpis">
        <Kpi
          icon={<Layers size={14} aria-hidden="true" />}
          label={progLabel}
          value={
            prog ? (
              <>
                {prog.done}
                <span className="kpi-of">/{prog.total}</span>
              </>
            ) : (
              '—'
            )
          }
          sub={!prog ? 'no cluster data' : prog.version ? `ready, joined, reporting ${prog.version}` : 'ready and joined, any version'}
          tone={prog && prog.total > 0 && prog.done === prog.total ? 'ok' : 'info'}
        >
          {prog && prog.total > 0 && (
            <span className="kpi-segs" aria-hidden="true">
              {Array.from({ length: prog.total }, (_, i) => (
                <i key={i} data-on={i < prog.done || undefined} />
              ))}
            </span>
          )}
        </Kpi>
        <Kpi
          icon={<HeartPulse size={14} aria-hidden="true" />}
          label="Cluster health"
          value={<span className="kpi-health">{es?.health ?? '—'}</span>}
          sub={es ? `${es.name}${es.phase ? ` · ${es.phase}` : ''}` : undefined}
          tone={healthTone(es?.health)}
        />
        <Kpi icon={<Activity size={14} aria-hidden="true" />} label="Search app" value={app.label} sub={app.detail} tone={app.tone} />
        <Kpi
          icon={<Clock3 size={14} aria-hidden="true" />}
          label="Elapsed"
          value={elapsed !== null ? formatDuration(elapsed) : '—'}
          sub={run ? (run.status === 'running' ? 'run in progress' : `run ${run.status === 'ok' ? 'finished' : run.status}`) : 'no run'}
          tone="neutral"
        />
        <Kpi icon={<ShieldCheck size={14} aria-hidden="true" />} label="Snapshot" value={snap.label} sub={snap.detail} tone={snap.tone} />
      </div>
    </section>
  );
}
