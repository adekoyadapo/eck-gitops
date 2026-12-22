import { useMemo } from 'react';
import { Activity, AlertTriangle, Crown, LoaderCircle, Server, ShieldAlert } from 'lucide-react';
import type { EceInstance } from '../contract.ts';
import { formatDuration, type Tone } from '../lib/derive.ts';
import { deriveEceView, type EceDerivedView, type EceTrafficView, type EceZoneView } from '../lib/ece.ts';
import { ECE_EXPLAIN } from '../lib/explain.ts';
import { useView } from '../view.ts';
import { StatusPill, VersionChip } from './bits.tsx';
import { useHover } from './hover.tsx';
import { ActorMark, Logo } from './Logo.tsx';

function shortInstance(name: string): string {
  const m = /^instance-0*(\d+)$/.exec(name);
  if (m) return `inst-${m[1].padStart(4, '0')}`;
  return name.length > 18 ? `${name.slice(0, 16)}…` : name;
}

function zoneTone(v: EceZoneView['visual']): Tone {
  switch (v) {
    case 'healthy':
      return 'ok';
    case 'growing':
    case 'shrinking':
    case 'upgrading':
      return 'info';
    case 'degraded':
      return 'bad';
  }
}

function instanceState(inst: EceInstance): { label: string; tone: Tone; spinning: boolean } {
  if (inst.maintenanceMode && inst.running) return { label: 'Draining', tone: 'info', spinning: true };
  if (inst.maintenanceMode) return { label: 'Maint', tone: 'warn', spinning: false };
  if (inst.running && inst.healthy) return { label: 'Healthy', tone: 'ok', spinning: false };
  if (inst.containerStarted && !inst.running) return { label: 'Starting', tone: 'info', spinning: true };
  if (!inst.containerStarted) return { label: 'Stopped', tone: 'neutral', spinning: false };
  return { label: 'Unhealthy', tone: 'bad', spinning: false };
}

function InstanceTile({ inst, targetVersion }: { inst: EceInstance; targetVersion: string | null }) {
  const hover = useHover(`ece:inst:${inst.name}`);
  const st = instanceState(inst);
  const onTarget = inst.running && inst.healthy && (targetVersion ? inst.version === targetVersion : true);
  const roleHint = inst.roles.length ? inst.roles.join(', ') : inst.resource;
  return (
    <div
      className="ece-inst"
      data-tone={st.tone}
      data-resource={inst.resource}
      data-target={onTarget || undefined}
      title={`${inst.name} (${inst.resource}) · ${roleHint}${inst.allocatorId ? ` · allocator ${inst.allocatorId}` : ''}`}
      {...hover}
    >
      <div className="ece-inst-top">
        <Logo name={inst.resource === 'kibana' ? 'kibana' : 'elasticsearch'} size={14} />
        <span className="ece-inst-name">{shortInstance(inst.name)}</span>
        {inst.isMaster && (
          <span className="node-crown" title="Elected master">
            <Crown size={13} aria-hidden="true" />
          </span>
        )}
        {inst.memoryMb !== null && <span className="ece-inst-mem">{inst.memoryMb >= 1024 ? `${(inst.memoryMb / 1024).toFixed(inst.memoryMb % 1024 ? 1 : 0)} GB` : `${inst.memoryMb} MB`}</span>}
      </div>
      <div className="ece-inst-mid">
        <VersionChip version={inst.version ?? '—'} target={onTarget} />
        <span className="ece-inst-state" data-tone={st.tone}>
          {st.spinning ? <LoaderCircle size={11} className="spin" aria-hidden="true" /> : <i className="ece-dot" aria-hidden="true" />}
          <span>{st.label}</span>
        </span>
      </div>
    </div>
  );
}

function ZoneCard({ zone, targetVersion }: { zone: EceZoneView; targetVersion: string | null }) {
  const hover = useHover(`ece:zone:${zone.zone}`);
  const tone = zoneTone(zone.visual);
  const allocText = zone.allocatorIds.length > 0 ? zone.allocatorIds.join(', ') : 'allocator unreported';
  return (
    <div className="ece-zone" data-visual={zone.visual} data-tone={tone}>
      <div className="ece-zone-head" {...hover}>
        <Server size={14} aria-hidden="true" />
        <b>{zone.zone}</b>
        <StatusPill tone={tone}>{zone.visualLabel}</StatusPill>
      </div>
      <div className="ece-zone-sub" title={allocText}>
        <span>{allocText}</span>
        <span>{zone.instances.length} container{zone.instances.length === 1 ? '' : 's'}</span>
      </div>
      {zone.instances.length === 0 ? (
        <p className="muted small">No instances reported in this zone.</p>
      ) : (
        <div className="ece-inst-list">
          {zone.instances.map((inst) => (
            <InstanceTile key={`${inst.resource}:${inst.name}`} inst={inst} targetVersion={targetVersion} />
          ))}
        </div>
      )}
    </div>
  );
}

function EceControlCard({ ece }: { ece: EceDerivedView }) {
  const hover = useHover('ece:api');
  const acting = ece.planStatus === 'running';
  const statusTone: Tone =
    ece.planStatus === 'failed'
      ? 'bad'
      : ece.planStatus === 'rolled-back'
        ? 'warn'
        : ece.planStatus === 'running'
          ? 'info'
          : ece.planStatus === 'succeeded'
            ? 'ok'
            : 'neutral';
  return (
    <div className="card opcard ece-control" data-anchor="ece:api" data-acting={acting || undefined} {...hover}>
      <div className="card-head">
        <span className="opcard-mark">
          <Logo name="elastic" size={22} />
          {acting && <i className="opcard-ring" aria-hidden="true" />}
        </span>
        <span className="card-title">
          ECE API
          <small>{ece.region ? `region ${ece.region}` : 'control plane'}</small>
        </span>
      </div>
      <dl className="ece-kv">
        <div>
          <dt>Plan status</dt>
          <dd>
            <StatusPill tone={statusTone}>{ece.planStatus}</StatusPill>
          </dd>
        </div>
        <div>
          <dt>Phase</dt>
          <dd>
            <code>{ece.phase}</code>
          </dd>
        </div>
        <div>
          <dt>Healthy</dt>
          <dd>
            <StatusPill tone={ece.healthy ? 'ok' : 'bad'}>{ece.healthy ? 'true' : 'false'}</StatusPill>
          </dd>
        </div>
        <div>
          <dt>Hop kind</dt>
          <dd>{ece.hopKind ? <span className="ece-hop">{ece.hopKind}</span> : '—'}</dd>
        </div>
        <div>
          <dt>Elapsed</dt>
          <dd>{ece.elapsedMs !== null ? formatDuration(ece.elapsedMs) : '—'}</dd>
        </div>
        <div>
          <dt>Attempt ID</dt>
          <dd>
            {ece.planAttemptId ? (
              <code className="ece-attempt" title={ece.planAttemptId}>
                {ece.planAttemptId}
              </code>
            ) : (
              '—'
            )}
          </dd>
        </div>
      </dl>
      <p className="ece-note">{ECE_EXPLAIN.growThenShrink}</p>
    </div>
  );
}

function EceTrafficCard({ traffic }: { traffic: EceTrafficView }) {
  const hover = useHover('ece:traffic');
  const modeTone: Tone =
    traffic.err > 0 ? 'warn' : traffic.mode === 'stop' ? 'neutral' : 'ok';
  return (
    <div className="card svccard ece-traffic" data-anchor="ece:traffic" {...hover}>
      <div className="card-head">
        <ActorMark actor="app" size={20} />
        <span className="card-title">
          Traffic probe
          <small>mode: {traffic.mode ?? 'unknown'}</small>
        </span>
        <StatusPill tone={modeTone}>{traffic.mode ?? 'reported'}</StatusPill>
      </div>
      <dl className="ece-kv ece-traffic-kv">
        <div>
          <dt>Requests</dt>
          <dd>
            <b>{traffic.ok.toLocaleString('en')}</b> ok · <b data-err={traffic.err > 0 || undefined}>{traffic.err.toLocaleString('en')}</b> err
          </dd>
        </div>
        <div>
          <dt>Reads / Writes</dt>
          <dd>
            R {traffic.readsOk}/{traffic.readsErr} · W {traffic.writesOk}/{traffic.writesErr}
          </dd>
        </div>
        <div>
          <dt>Failed window</dt>
          <dd data-err={traffic.failedWindows > 0 || undefined}>{traffic.failedWindowText}</dd>
        </div>
      </dl>
    </div>
  );
}

function EceKibanaCard({ ece }: { ece: EceDerivedView }) {
  const hover = useHover('ece:kb');
  const cur = ece.kibanaVersion;
  const tgt = ece.kibanaTargetVersion;
  const kbHealthy = ece.kibana ? ece.kibana.healthy : ece.healthy;
  const kbCount = ece.kibana?.instances.length ?? ece.zones.reduce((n, z) => n + z.kbInstances.length, 0);
  return (
    <div className="card svccard" data-anchor="ece:kb" {...hover}>
      <div className="card-head">
        <Logo name="kibana" size={20} />
        <span className="card-title">
          Kibana {ece.kibana?.refId ?? 'main-kibana'}
          <small>
            {cur ? `live ${cur}` : 'version unreported'}
            {tgt && tgt !== cur ? ` → target ${tgt}` : ''}
          </small>
        </span>
      </div>
      <div className="svc-status">
        <StatusPill tone={kbHealthy ? 'ok' : 'bad'}>{kbHealthy ? 'healthy' : 'unhealthy'}</StatusPill>
        <span className="svc-detail">
          {kbCount > 0 ? `${kbCount} instance${kbCount === 1 ? '' : 's'}` : `${ece.kibana?.zoneCount ?? 1} zone`}
        </span>
      </div>
    </div>
  );
}

export function EceView() {
  const { state, run, now, replay } = useView();
  const ece = useMemo(() => deriveEceView(state, run, now), [state, run, now]);
  const empty = !state.ece && !run;
  const versionChanged = Boolean(ece.currentVersion && ece.targetVersion && ece.currentVersion !== ece.targetVersion);

  return (
    <section className="panel cluster ece-cluster" aria-label="ECE deployment">
      <header className="cluster-head ece-head">
        <span className="cluster-name">
          <Logo name="elastic" size={20} />
          <b>{ece.deploymentName}</b>
          {ece.deploymentId && <small title={ece.deploymentId}>{ece.deploymentId.slice(0, 12)}</small>}
        </span>
        {ece.hopKind && (
          <span className="chip ece-hop-chip" data-tone="info">
            {ece.hopKind} hop
          </span>
        )}
        {(ece.currentVersion || ece.targetVersion) && (
          <span className="ece-versions" aria-label="Current and target versions">
            <span className="lbl">live</span>
            <VersionChip version={ece.currentVersion} target={!versionChanged && Boolean(ece.currentVersion)} />
            {ece.targetVersion && ece.targetVersion !== ece.currentVersion && (
              <>
                <span className="ece-arrow" aria-hidden="true">→</span>
                <span className="lbl">target</span>
                <VersionChip version={ece.targetVersion} target={ece.planStatus === 'succeeded'} />
              </>
            )}
          </span>
        )}
        <span className="chip" data-tone={ece.healthy ? 'ok' : 'bad'}>
          <Activity size={13} aria-hidden="true" /> healthy: {ece.healthy ? 'true' : 'false'}
        </span>
        {ece.endpoint && <code className="ece-endpoint" title="Public Elasticsearch endpoint (credentials scrubbed)">{ece.endpoint}</code>}
      </header>

      {ece.failedPlan && (
        <div className="ece-banner" data-tone="bad" role="alert">
          <ShieldAlert size={18} aria-hidden="true" />
          <div className="ece-banner-body">
            <div className="ece-banner-top">
              <b>
                Failed plan{ece.failedPlan.failedStepLabel ? ` at "${ece.failedPlan.failedStepLabel}"` : ''}
                {ece.failedPlan.failedStepId ? ` (${ece.failedPlan.failedStepId})` : ''}
              </b>
              {ece.failedPlan.stayedOnPreviousVersion && (
                <StatusPill tone={ece.healthy ? 'ok' : 'warn'}>
                  Still on previous version{ece.failedPlan.liveVersion ? ` (${ece.failedPlan.liveVersion})` : ''}
                </StatusPill>
              )}
              {ece.failedPlan.rolledBack && <StatusPill tone="info">Candidate cleaned up</StatusPill>}
            </div>
            <p className="ece-banner-err">{ece.failedPlan.error}</p>
            <small>{ECE_EXPLAIN.failedPlan}</small>
          </div>
        </div>
      )}

      {ece.degraded && !ece.failedPlan && (
        <div className="ece-banner" data-tone="warn" role="status">
          <AlertTriangle size={16} aria-hidden="true" />
          <div className="ece-banner-body">
            <b>ECE API polling degraded</b>
            {ece.apiError && <p className="ece-banner-err">{ece.apiError}</p>}
          </div>
        </div>
      )}

      {empty ? (
        <div className="empty">
          <p>No ECE deployment data.</p>
          <small>
            {replay?.source === 'recorded'
              ? 'This recording carries step events only.'
              : (state.errors[0] ?? 'The bridge reports no active eck-flow-* ECE deployment.')}
          </small>
        </div>
      ) : (
        <div className="cluster-grid ece-grid">
          <div className="col col-ops">
            <EceControlCard ece={ece} />
          </div>
          <div className="col col-es">
            <div className="card escard ece-zones-card" data-anchor="ece:es">
              <div className="card-head">
                <Logo name="elasticsearch" size={20} />
                <span className="card-title">
                  Elasticsearch {ece.elasticsearch?.refId ?? 'main-elasticsearch'}
                  <small>
                    {ece.zoneCount} availability zone{ece.zoneCount === 1 ? '' : 's'}
                    {ece.elasticsearch?.status ? ` · ${ece.elasticsearch.status}` : ''}
                  </small>
                </span>
                <StatusPill tone={ece.healthy ? 'ok' : 'bad'}>{ece.healthy ? 'healthy' : 'unhealthy'}</StatusPill>
              </div>
              {ece.zones.length === 0 ? (
                <p className="muted small ece-zones-empty">
                  {ece.zoneCount > 0
                    ? `${ece.zoneCount} availability zone${ece.zoneCount === 1 ? '' : 's'} configured; instance details not reported yet.`
                    : 'No availability zone instances reported.'}
                </p>
              ) : (
                <div className="ece-zones" data-zones={Math.min(3, Math.max(1, ece.zones.length))}>
                  {ece.zones.map((z) => (
                    <ZoneCard key={z.zone} zone={z} targetVersion={ece.targetVersion} />
                  ))}
                </div>
              )}
            </div>
          </div>
          <div className="col col-svc">
            <EceKibanaCard ece={ece} />
            {ece.traffic ? (
              <EceTrafficCard traffic={ece.traffic} />
            ) : (
              <div className="card svccard ece-plan-note">
                <div className="card-head">
                  <Server size={18} aria-hidden="true" />
                  <span className="card-title">
                    Plan execution
                    <small>API-managed lifecycle</small>
                  </span>
                </div>
                <p className="ece-note">{ECE_EXPLAIN.planChange}</p>
              </div>
            )}
          </div>
        </div>
      )}
    </section>
  );
}
