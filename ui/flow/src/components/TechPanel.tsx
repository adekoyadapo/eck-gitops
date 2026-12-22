import { useMemo, useState, type ReactNode } from 'react';
import type { FlowState, RunState } from '../contract.ts';
import { actorLabel, isEceFlow } from '../lib/actors.ts';
import { allNodes, deliveryKind, formatAgo, formatDuration, ms, podVisual, replayBadgeInfo, VISUAL_LABEL } from '../lib/derive.ts';
import { deriveEceView, eceStepMeta } from '../lib/ece.ts';
import { waitReasons } from '../lib/explain.ts';
import { useView, type View } from '../view.ts';
import { WaitList } from './bits.tsx';
import { ActorMark } from './Logo.tsx';
import { AppliedManifests, ArgoWaves, EcePlanAttempts, HelmReleases } from './Delivery.tsx';

const TABS = ['now', 'delivery', 'resources', 'events', 'source'] as const;
type Tab = (typeof TABS)[number];
const TAB_LABEL: Record<Tab, string> = { now: 'Now', delivery: 'Delivery', resources: 'Resources', events: 'K8s events', source: 'Data' };

interface EcePlanLogEntry {
  key: string;
  ts: string | null;
  kind: 'Normal' | 'Warning';
  status: string;
  target: string;
  message: string;
}

function buildEcePlanEvents(view: View): EcePlanLogEntry[] {
  const ece = view.state.ece;
  if (!ece) return [];
  const entries: EcePlanLogEntry[] = [];
  for (let i = 0; i < ece.steps.length; i++) {
    const s = ece.steps[i];
    if (s.status === 'pending' && !s.startedAt && !s.detail) continue;
    const meta = eceStepMeta(s.id, s.resource, s.label, s.known);
    const ts = s.endedAt ?? s.startedAt;
    const status = s.status === 'ok' ? 'done' : s.stage && s.status === 'running' ? s.stage : s.status;
    entries.push({
      key: `${s.resource}:${s.id}:${i}`,
      ts,
      kind: s.status === 'failed' ? 'Warning' : 'Normal',
      status,
      target: `${s.resource}/${s.id}`,
      message: s.detail ? `${meta.label} — ${s.detail}` : meta.label,
    });
  }
  if (ece.failedAttempt) {
    const fa = ece.failedAttempt;
    const dup = entries.some((e) => e.kind === 'Warning' && e.message.includes(fa.error));
    if (!dup) {
      entries.push({
        key: `failed:${fa.attemptId ?? 'attempt'}`,
        ts: fa.endedAt ?? fa.startedAt,
        kind: 'Warning',
        status: fa.rolledBack ? 'rolled-back' : 'failed',
        target: fa.failedStepId ? `plan/${fa.failedStepId}` : 'plan/attempt',
        message: fa.error,
      });
    }
  }
  return entries.reverse();
}

export function TechPanel({ initialTab, extra }: { initialTab?: string; extra?: ReactNode }) {
  const view = useView();
  const eceMode = isEceFlow(view.flow, view.state, view.run);
  const delivery = deliveryKind(view);
  const planEvents = useMemo(() => (eceMode ? buildEcePlanEvents(view) : []), [eceMode, view]);
  const hasEventsTab = !eceMode || planEvents.length > 0 || initialTab === 'events';
  const tabs = TABS.filter((t) => (t !== 'delivery' || delivery) && (t !== 'events' || hasEventsTab));
  const [chosen, setTab] = useState<Tab>(() => (TABS as readonly string[]).includes(initialTab ?? '') ? (initialTab as Tab) : 'now');
  const tab = tabs.includes(chosen) ? chosen : 'now';
  const evCount = eceMode ? planEvents.length : view.state.events.length;
  const label = (t: Tab) => {
    if (t === 'delivery') {
      return delivery === 'argocd'
        ? 'Argo CD waves'
        : delivery === 'kubectl'
          ? 'Applied manifests'
          : delivery === 'ece'
            ? 'Plan attempts'
            : 'Helm releases';
    }
    if (t === 'events') return eceMode ? 'Plan events' : 'K8s events';
    return TAB_LABEL[t];
  };
  return (
    <section className="panel tech" aria-label="Technical detail">
      <div className="tabs" role="tablist" aria-label="Technical detail">
        {tabs.map((t) => (
          <button key={t} type="button" role="tab" id={`tab-${t}`} aria-selected={tab === t} aria-controls={`tabpanel-${t}`} onClick={() => setTab(t)}>
            {label(t)}
            {t === 'events' && evCount > 0 && <span className="tab-count">{evCount}</span>}
            {t === 'source' && view.state.errors.length > 0 && <span className="tab-count" data-tone="warn">{view.state.errors.length}</span>}
          </button>
        ))}
      </div>
      <div className="tabpanel" role="tabpanel" id={`tabpanel-${tab}`} aria-labelledby={`tab-${tab}`} tabIndex={0}>
        {tab === 'now' && <NowTab view={view} />}
        {tab === 'delivery' && delivery === 'argocd' && <ArgoWaves view={view} />}
        {tab === 'delivery' && delivery === 'helm' && <HelmReleases view={view} />}
        {tab === 'delivery' && delivery === 'kubectl' && <AppliedManifests view={view} />}
        {tab === 'delivery' && delivery === 'ece' && <EcePlanAttempts view={view} />}
        {tab === 'resources' && <ResourcesTab state={view.state} run={view.run} flow={view.flow} />}
        {tab === 'events' && (eceMode ? <EceEventsTab view={view} entries={planEvents} /> : <EventsTab view={view} />)}
        {tab === 'source' && <SourceTab view={view} extra={extra} />}
      </div>
    </section>
  );
}

function NowTab({ view }: { view: View }) {
  const { run, state, now, flow } = view;
  if (isEceFlow(flow, state, run)) {
    const ece = deriveEceView(state, run, now);
    const active = ece.steps.find((s) => s.status === 'running') ?? ece.steps.find((s) => s.status === 'failed') ?? [...ece.steps].reverse().find((s) => s.status === 'ok');
    return (
      <div className="tech-now">
        <div className="tech-step" data-status={active?.status ?? 'pending'}>
          {active ? (
            <>
              <div className="tech-step-head">
                <ActorMark actor={active.actor} size={18} />
                <b title={active.tooltip}>{active.label}</b>
                <code>{active.rawId}</code>
                <span className="muted">
                  {actorLabel(active.actor)} · {active.status === 'ok' ? 'done' : active.status}
                  {active.durationMs !== null ? ` · ${formatDuration(active.durationMs)}` : ''}
                </span>
              </div>
              {active.detail && <p className="tech-detail">{active.detail}</p>}
            </>
          ) : (
            <p className="muted">No active ECE plan step.</p>
          )}
          {ece.failedPlan && <p className="tech-detail">{ece.failedPlan.error}</p>}
        </div>
        <div className="tech-block">
          <h3>Deployment summary</h3>
          <dl className="kv">
            <dt>Phase</dt>
            <dd><code>{ece.phase}</code></dd>
            <dt>Healthy</dt>
            <dd>{ece.healthy ? 'true' : 'false'}</dd>
            <dt>Attempt</dt>
            <dd>{ece.planAttemptId ? <code>{ece.planAttemptId}</code> : '—'}</dd>
          </dl>
        </div>
      </div>
    );
  }
  const current = run?.steps.find((s) => s.id === run.currentStep) ?? null;
  const failed = run ? (run.steps.find((s) => s.status === 'failed' && s.expect !== 'failed') ?? [...run.steps].reverse().find((s) => s.status === 'failed')) : undefined;
  const step = current ?? failed ?? (run ? [...run.steps].reverse().find((s) => s.status !== 'pending' && s.status !== 'skipped') : undefined);
  const waits = waitReasons(state, run);
  return (
    <div className="tech-now">
      {run?.command && (
        <p className="tech-runcmd">
          Run started with <code>{run.command}</code>
        </p>
      )}
      {step ? (
        <div className="tech-step" data-status={step.status}>
          <div className="tech-step-head">
            <ActorMark actor={step.actor} size={18} />
            <b>{step.title}</b>
            <span className="muted">
              {actorLabel(step.actor)} · {step.status}
              {step.startedAt ? ` · ${formatDuration((ms(step.endedAt) ?? now) - (ms(step.startedAt) ?? now))}` : ''}
            </span>
          </div>
          {step.command && (
            <pre className="cmd">
              <span aria-hidden="true">$ </span>
              {step.command}
            </pre>
          )}
          {step.detail && <p className="tech-detail">{step.detail}</p>}
          {step.notes.length > 0 && (
            <ul className="tech-notes">
              {step.notes.slice(-5).map((n, i) => (
                <li key={i}>
                  <time>{formatAgo(now - (ms(n.ts) ?? now))}</time>
                  {n.actor && <b>{actorLabel(n.actor)}</b>} {n.detail}
                </li>
              ))}
            </ul>
          )}
        </div>
      ) : (
        <p className="muted">No step running.</p>
      )}
      <div className="tech-block">
        <h3>Reported waits</h3>
        <WaitList waits={waits} />
      </div>
      {run?.notes && run.notes.length > 0 && (
        <div className="tech-block">
          <h3>Run notes</h3>
          <ul className="tech-notes">
            {run.notes.slice(-6).map((n, i) => (
              <li key={i}>
                <time>{formatAgo(now - (ms(n.ts) ?? now))}</time>
                {n.actor && <b>{actorLabel(n.actor)}</b>} {n.detail}
              </li>
            ))}
          </ul>
        </div>
      )}
    </div>
  );
}

function ResourcesTab({ state, run, flow }: { state: FlowState; run: RunState | null; flow: string | null }) {
  if (isEceFlow(flow, state, run) && state.ece) {
    const ece = state.ece;
    const allInsts = ece.zones.flatMap((z) => z.instances);
    return (
      <div className="tech-res">
        <div className="tech-block">
          <h3>
            ECE {ece.deploymentName ?? 'deployment'}{' '}
            <span className="muted">
              live {ece.currentVersion ?? '?'}
              {ece.targetVersion && ece.targetVersion !== ece.currentVersion ? ` → target ${ece.targetVersion}` : ''} · {ece.zoneCount} zone{ece.zoneCount === 1 ? '' : 's'} · healthy {ece.healthy ? 'true' : 'false'}
            </span>
          </h3>
          {allInsts.length === 0 ? (
            <p className="muted small">No ECE container instances reported.</p>
          ) : (
            <table className="tbl">
              <thead>
                <tr>
                  <th>Instance</th>
                  <th>Resource</th>
                  <th>Zone</th>
                  <th>Allocator</th>
                  <th>Version</th>
                  <th>Running</th>
                  <th>Healthy</th>
                  <th>Maint</th>
                </tr>
              </thead>
              <tbody>
                {allInsts.map((inst) => (
                  <tr key={`${inst.resource}:${inst.name}`}>
                    <td>
                      <code>{inst.name}</code>
                      {inst.isMaster && <span className="tag">master</span>}
                    </td>
                    <td>{inst.resource}</td>
                    <td><code>{inst.zone}</code></td>
                    <td className="muted">{inst.allocatorId ?? '—'}</td>
                    <td>{inst.version ?? '—'}</td>
                    <td>{inst.running ? 'yes' : 'no'}</td>
                    <td>{inst.healthy ? 'yes' : 'no'}</td>
                    <td>{inst.maintenanceMode ? 'yes' : 'no'}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </div>
      </div>
    );
  }
  return (
    <div className="tech-res">
      {state.elasticsearch.map((es) => (
        <div className="tech-block" key={es.name}>
          <h3>
            Elasticsearch {es.name} <span className="muted">spec {es.specVersion} · reports {es.statusVersion ?? '?'} · {es.health} · {es.phase ?? '—'}</span>
          </h3>
          <table className="tbl">
            <thead>
              <tr>
                <th>Pod</th>
                <th>Image</th>
                <th>Reports</th>
                <th>State</th>
                <th>Ready</th>
                <th>Joined</th>
                <th>K8s node</th>
              </tr>
            </thead>
            <tbody>
              {allNodes(es).map((n) => (
                <tr key={n.name} data-visual={podVisual(n, run)}>
                  <td>
                    <code>{n.name}</code>
                    {n.isElectedMaster && <span className="tag">master</span>}
                  </td>
                  <td>{n.version ?? 'unknown'}</td>
                  <td>{n.joined ? (n.esVersion ?? 'unknown') : '—'}</td>
                  <td>{VISUAL_LABEL[podVisual(n, run)]}</td>
                  <td>{n.ready ? 'yes' : 'no'}</td>
                  <td>{n.joined ? 'yes' : 'no'}</td>
                  <td className="muted">{n.k8sNode ?? '—'}</td>
                </tr>
              ))}
            </tbody>
          </table>
          <h3 className="tech-sub">
            Operator upgrade queue <span className="muted">status.inProgressOperations.upgrade.nodes</span>
          </h3>
          {es.upgradeInProgress.length === 0 ? (
            <p className="muted small">No node listed.</p>
          ) : (
            <table className="tbl">
              <thead>
                <tr>
                  <th>Node</th>
                  <th>Status</th>
                  <th>Predicate</th>
                  <th>Message</th>
                </tr>
              </thead>
              <tbody>
                {es.upgradeInProgress.map((u, i) => (
                  <tr key={`${u.name}-${i}`}>
                    <td>
                      <code>{u.name}</code>
                    </td>
                    <td>{u.status ?? '—'}</td>
                    <td>{u.predicate ? <code>{u.predicate}</code> : '—'}</td>
                    <td className="muted">{u.message ?? '—'}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </div>
      ))}
      {state.kibana && (
        <div className="tech-block">
          <h3>
            Kibana {state.kibana.name} <span className="muted">spec {state.kibana.specVersion} · reports {state.kibana.statusVersion ?? '?'} · {state.kibana.health}</span>
          </h3>
          <table className="tbl">
            <tbody>
              {state.kibana.pods.map((p) => (
                <tr key={p.name}>
                  <td>
                    <code>{p.name}</code>
                  </td>
                  <td>{p.version ?? '?'}</td>
                  <td>{VISUAL_LABEL[podVisual(p, run)]}</td>
                  <td>{p.reason ?? ''}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}

function EceEventsTab({ view, entries }: { view: View; entries: EcePlanLogEntry[] }) {
  if (!entries.length) return <p className="muted">No ECE plan attempt log entries reported.</p>;
  return (
    <ol className="k8s-events" aria-label="ECE plan events">
      {entries.map((e) => {
        const at = ms(e.ts);
        return (
          <li key={e.key} data-type={e.kind}>
            <time>{at !== null ? formatAgo(view.now - at) : '—'}</time>
            <span className="ev-reason">{e.status}</span>
            <code className="ev-obj">{e.target}</code>
            <span className="ev-msg">{e.message}</span>
          </li>
        );
      })}
    </ol>
  );
}

function EventsTab({ view }: { view: View }) {
  const list = [...view.state.events].reverse();
  if (!list.length) return <p className="muted">No Kubernetes events reported.</p>;
  return (
    <ol className="k8s-events">
      {list.map((e, i) => (
        <li key={`${e.ts}-${i}`} data-type={e.type}>
          <time>{formatAgo(view.now - (ms(e.ts) ?? view.now))}</time>
          <span className="ev-reason">{e.reason}</span>
          <code className="ev-obj">{e.object}</code>
          <span className="ev-msg">{e.message}</span>
        </li>
      ))}
    </ol>
  );
}

function SourceTab({ view, extra }: { view: View; extra?: ReactNode }) {
  const s = view.state;
  const detected = Object.entries(s.detected).filter(([, v]) => v).map(([k]) => k);
  const badge = replayBadgeInfo(view.replay);
  return (
    <div className="tech-source">
      <dl className="kv">
        <dt>View</dt>
        <dd>{view.mode === 'live' ? 'Live from the flow bridge' : `${badge.main} (${badge.sub})`}</dd>
        {view.replay && (
          <>
            <dt>Replay</dt>
            <dd>
              <code>{view.replay.id}</code> · {formatDuration(view.replay.durationMs)} · outcome {view.replay.outcome}
            </dd>
            {view.replay.origin && (
              <>
                <dt>Origin</dt>
                <dd>{view.replay.origin}</dd>
              </>
            )}
            <dt>{view.replay.source === 'recorded' ? 'Recorded' : view.replay.source === 'synthetic' ? 'Generated' : 'Authored'}</dt>
            <dd>{view.replay.recordedAt}</dd>
          </>
        )}
        <dt>Bridge mode</dt>
        <dd>{s.mode}</dd>
        <dt>Flow</dt>
        <dd>{s.flow ?? 'none'}{detected.length ? ` · detected: ${detected.join(', ')}` : ''}</dd>
        <dt>State time</dt>
        <dd>{s.generatedAt}</dd>
        <dt>Run</dt>
        <dd>{view.run ? `${view.run.id} · ${view.run.status}` : 'none'}</dd>
      </dl>
      {extra}
      <div className="tech-block">
        <h3>Collector problems</h3>
        {s.errors.length === 0 ? (
          <p className="muted">None reported.</p>
        ) : (
          <ul className="tech-errors">
            {s.errors.map((e, i) => (
              <li key={i}>{e}</li>
            ))}
          </ul>
        )}
      </div>
    </div>
  );
}
