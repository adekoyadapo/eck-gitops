import { useState, type ReactNode } from 'react';
import type { FlowState, RunState } from '../contract.ts';
import { actorLabel } from '../lib/actors.ts';
import { allNodes, deliveryKind, formatAgo, formatDuration, ms, podVisual, VISUAL_LABEL } from '../lib/derive.ts';
import { waitReasons } from '../lib/explain.ts';
import { useView, type View } from '../view.ts';
import { WaitList } from './bits.tsx';
import { ActorMark } from './Logo.tsx';
import { ArgoWaves, HelmReleases } from './Delivery.tsx';

const TABS = ['now', 'delivery', 'resources', 'events', 'source'] as const;
type Tab = (typeof TABS)[number];
const TAB_LABEL: Record<Tab, string> = { now: 'Now', delivery: 'Delivery', resources: 'Resources', events: 'K8s events', source: 'Data' };

export function TechPanel({ initialTab, extra }: { initialTab?: string; extra?: ReactNode }) {
  const view = useView();
  const delivery = deliveryKind(view);
  const tabs = TABS.filter((t) => t !== 'delivery' || delivery);
  const [chosen, setTab] = useState<Tab>(() => (TABS as readonly string[]).includes(initialTab ?? '') ? (initialTab as Tab) : 'now');
  const tab = tabs.includes(chosen) ? chosen : 'now';
  const evCount = view.state.events.length;
  const label = (t: Tab) => (t === 'delivery' ? (delivery === 'argocd' ? 'Argo CD waves' : 'Helm releases') : TAB_LABEL[t]);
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
        {tab === 'resources' && <ResourcesTab state={view.state} run={view.run} />}
        {tab === 'events' && <EventsTab view={view} />}
        {tab === 'source' && <SourceTab view={view} extra={extra} />}
      </div>
    </section>
  );
}

function NowTab({ view }: { view: View }) {
  const { run, state, now } = view;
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

function ResourcesTab({ state, run }: { state: FlowState; run: RunState | null }) {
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
  return (
    <div className="tech-source">
      <dl className="kv">
        <dt>View</dt>
        <dd>{view.mode === 'live' ? 'Live from the flow bridge' : `Replay (${view.replay?.source ?? '?'})`}</dd>
        {view.replay && (
          <>
            <dt>Replay</dt>
            <dd>
              <code>{view.replay.id}</code> · {formatDuration(view.replay.durationMs)} · outcome {view.replay.outcome}
            </dd>
            <dt>{view.replay.source === 'recorded' ? 'Recorded' : 'Authored'}</dt>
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
