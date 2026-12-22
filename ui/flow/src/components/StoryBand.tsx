import { motion } from 'motion/react';
import { Activity, Clock3, GitBranch, HeartPulse, Layers, Server, ShieldCheck } from 'lucide-react';
import type { ReactNode } from 'react';
import type { Connection } from '../data/useLive.ts';
import { flowInfo, isEceFlow } from '../lib/actors.ts';
import {
  focusCluster,
  formatAgo,
  formatDuration,
  healthTone,
  narrate,
  nodeProgress,
  readSnapshot,
  replayBadgeInfo,
  runElapsed,
  type Tone,
} from '../lib/derive.ts';
import { deriveEceView } from '../lib/ece.ts';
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
  const badge = replayBadgeInfo(view.replay);
  return (
    <div className="modebadge" data-mode="replay" data-source={badge.dataSource} role="status" title={badge.tooltip}>
      <span className="modebadge-main">{badge.main}</span>
      <small>{badge.sub}</small>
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
  const eceMode = isEceFlow(view.flow, state, run);
  const app = view.app;
  const n = narrate(state, run, view.mode, app);
  // At high speed the line changes faster than a fade could finish.
  const fade = view.speed >= 8 ? 0 : 0.2;

  if (eceMode) {
    const ece = deriveEceView(state, run, now);
    const healthyZones = ece.zones.filter((z) => z.healthy).length;
    const totalZones = Math.max(ece.zoneCount, ece.zones.length);
    const hopLabel = ece.hopKind ? `${ece.hopKind[0].toUpperCase()}${ece.hopKind.slice(1)}` : (run?.kind ? `${run.kind[0].toUpperCase()}${run.kind.slice(1)}` : null);
    const verFrom = ece.failedPlan?.liveVersion ?? ece.previousVersion ?? ece.currentVersion;
    const verTo = ece.targetVersion ?? ece.currentVersion;
    const outcomeStatus = ece.planStatus === 'succeeded' ? 'ok' : ece.planStatus === 'failed' ? 'failed' : ece.planStatus === 'rolled-back' ? 'rolled-back' : null;
    return (
      <section className="story" aria-label="Summary">
        <ModeBadge connection={connection} lastUpdate={lastUpdate} now={wallNow} />
        <div className="story-main">
          <div className="story-kicker">
            <span>ECE</span>
            {hopLabel && <span>{hopLabel}</span>}
            {verFrom && verTo && verFrom !== verTo ? (
              <span className="story-versions">
                {verFrom} <b aria-label="to">→</b> {verTo}
              </span>
            ) : ece.currentVersion ? (
              <span className="story-versions">{ece.currentVersion}</span>
            ) : null}
            {ece.planAttemptId && (
              <span className="story-runid" title={`Plan attempt ${ece.planAttemptId}`}>
                attempt {ece.planAttemptId.slice(0, 12)}
              </span>
            )}
            {outcomeStatus && (
              <span className="story-outcome" data-status={outcomeStatus}>
                {ece.planStatus}
              </span>
            )}
            {ece.failedPlan?.stayedOnPreviousVersion && (
              <span className="story-outcome" data-status="rolled-back">
                still on {ece.failedPlan.liveVersion ?? 'previous version'}
              </span>
            )}
          </div>
          <div className="story-now" aria-live="polite">
            <motion.p
              key={n.text}
              title={n.text}
              data-tone={n.tone}
              initial={fade ? { opacity: 0.65, y: 4 } : false}
              animate={{ opacity: 1, y: 0 }}
              transition={{ duration: fade, ease: 'easeOut' }}
            >
              {n.text}
            </motion.p>
          </div>
        </div>
        <div className="kpis">
          <Kpi
            icon={<Server size={14} aria-hidden="true" />}
            label="Zones"
            value={
              totalZones > 0 ? (
                <>
                  {healthyZones}
                  <span className="kpi-of">/{totalZones}</span>
                </>
              ) : (
                '—'
              )
            }
            sub={totalZones > 0 ? `${totalZones} availability zone${totalZones === 1 ? '' : 's'}` : 'no deployment'}
            tone={totalZones > 0 && healthyZones === totalZones ? 'ok' : totalZones > 0 ? 'info' : 'neutral'}
          >
            {totalZones > 0 && (
              <span className="kpi-segs" aria-hidden="true">
                {Array.from({ length: totalZones }, (_, i) => (
                  <i key={i} data-on={i < healthyZones || undefined} />
                ))}
              </span>
            )}
          </Kpi>
          <Kpi
            icon={<HeartPulse size={14} aria-hidden="true" />}
            label="Healthy"
            value={<span className="kpi-health">{ece.healthy ? 'true' : 'false'}</span>}
            sub={`${ece.deploymentName} · ${ece.phase}`}
            tone={ece.healthy ? 'ok' : 'bad'}
          />
          <Kpi
            icon={<GitBranch size={14} aria-hidden="true" />}
            label="Version"
            value={
              ece.currentVersion && ece.targetVersion && ece.currentVersion !== ece.targetVersion ? (
                <span className="kpi-verpair">
                  {ece.currentVersion} → {ece.targetVersion}
                </span>
              ) : (
                (ece.currentVersion ?? '—')
              )
            }
            sub={`${ece.hopKind ? `${ece.hopKind} hop` : 'steady'}${ece.kibanaVersion ? ` · KB ${ece.kibanaVersion}` : ''}`}
            tone={ece.planStatus === 'running' ? 'info' : ece.healthy ? 'ok' : 'neutral'}
          />
          <Kpi
            icon={<Clock3 size={14} aria-hidden="true" />}
            label="Elapsed"
            value={ece.elapsedMs !== null ? formatDuration(ece.elapsedMs) : '—'}
            sub={ece.planAttemptId ? `attempt ${ece.planAttemptId.slice(0, 8)}` : `plan ${ece.planStatus}`}
            tone="neutral"
          />
          <Kpi
            icon={<Activity size={14} aria-hidden="true" />}
            label="Traffic"
            value={ece.traffic ? (ece.traffic.mode ?? 'active') : 'Optional'}
            sub={
              ece.traffic
                ? `${ece.traffic.ok} ok · ${ece.traffic.err} err · win ${ece.traffic.failedWindowText}`
                : 'no traffic probe reported'
            }
            tone={ece.traffic ? (ece.traffic.err > 0 ? 'warn' : 'ok') : 'neutral'}
          />
        </div>
      </section>
    );
  }

  const es = focusCluster(state, run);
  const prog = es ? nodeProgress(es, run) : null;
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
          <motion.p
            key={n.text}
            title={n.text}
            data-tone={n.tone}
            initial={fade ? { opacity: 0.65, y: 4 } : false}
            animate={{ opacity: 1, y: 0 }}
            transition={{ duration: fade, ease: 'easeOut' }}
          >
            {n.text}
          </motion.p>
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
