import { useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { Crown } from 'lucide-react';
import type { Actor, EsNode, FlowState, PodState, RunState } from '../contract.ts';
import { actorInfo, actorLabel, isEceFlow } from '../lib/actors.ts';
import {
  allNodes,
  appTotals,
  componentActions,
  formatAgo,
  formatDuration,
  healthTone,
  ms,
  podVisual,
  readSnapshot,
  replayBadgeInfo,
  visualTone,
  VISUAL_LABEL,
  type ComponentAction,
  type ComponentMatcher,
  type ObservedAction,
  type Tone,
} from '../lib/derive.ts';
import { deriveEceView } from '../lib/ece.ts';
import {
  BENIGN_CONDITIONS,
  COMPONENT_EXPLAIN,
  conditionTone,
  ECE_EXPLAIN,
  kibanaExpectation,
  kibanaWaitingOnEs,
  PREDICATES,
  queueFor,
  stepExplain,
  waitReasons,
  type WaitReason,
} from '../lib/explain.ts';
import { upgradeOrder } from '../lib/topology.ts';
import { useView, type View } from '../view.ts';
import { useHoverApi } from './hover.tsx';
import { ActorMark, Logo } from './Logo.tsx';
import { StatusPill, WaitList } from './bits.tsx';

const CARD_W = 372;

export function HoverCard() {
  const { activeId, anchor: firstAnchor, keep, hide } = useHoverApi();
  const view = useView();
  const ref = useRef<HTMLDivElement>(null);
  const [pos, setPos] = useState<{ left: number; top: number; side: 'left' | 'right' } | null>(null);
  // A re-rendered anchor is found again by its id.
  const anchor =
    firstAnchor && !firstAnchor.isConnected && activeId
      ? document.querySelector<HTMLElement>(`[data-hover-id="${CSS.escape(activeId)}"]`)
      : firstAnchor;

  useLayoutEffect(() => {
    if (!anchor || !ref.current) return;
    const r = anchor.getBoundingClientRect();
    const h = ref.current.offsetHeight;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const gap = 12;
    let side: 'left' | 'right' = r.right + gap + CARD_W <= vw - 8 ? 'right' : 'left';
    let left = side === 'right' ? r.right + gap : r.left - gap - CARD_W;
    if (left < 8) {
      side = 'right';
      left = Math.min(Math.max(8, r.left), vw - CARD_W - 8);
    }
    const top = Math.min(Math.max(8, r.top + r.height / 2 - Math.min(h, 260) / 2), vh - h - 8);
    const next = { left, top: Math.max(8, top), side };
    setPos((p) => (p && p.left === next.left && p.top === next.top && p.side === next.side ? p : next));
  }, [anchor, activeId, view]);

  if (!activeId || !anchor) return null;
  const body = renderBody(activeId, view);
  if (!body) return null;
  return (
    <div
      id="hover-card"
      role="tooltip"
      ref={ref}
      className="hc"
      data-side={pos?.side}
      style={{ left: pos?.left ?? -9999, top: pos?.top ?? 0, width: CARD_W, visibility: pos ? 'visible' : 'hidden' }}
      onMouseEnter={keep}
      onMouseLeave={() => hide(activeId)}
    >
      {body}
      <footer className="hc-foot">
        {view.mode === 'live' ? 'Live from the flow bridge' : `${replayBadgeInfo(view.replay).main} · ${replayBadgeInfo(view.replay).sub}`}
        <span>Esc to close</span>
      </footer>
    </div>
  );
}

// ---------------------------------------------------------------------------

function Head({ mark, title, sub, pill }: { mark: ReactNode; title: string; sub?: string; pill?: ReactNode }) {
  return (
    <header className="hc-head">
      <span className="hc-mark">{mark}</span>
      <span className="hc-titles">
        <strong>{title}</strong>
        {sub && <small>{sub}</small>}
      </span>
      {pill}
    </header>
  );
}

function Facts({ rows }: { rows: [string, ReactNode][] }) {
  const shown = rows.filter(([, v]) => v !== null && v !== undefined && v !== '');
  if (!shown.length) return null;
  return (
    <dl className="hc-facts">
      {shown.map(([k, v]) => (
        <div key={k}>
          <dt>{k}</dt>
          <dd>{v}</dd>
        </div>
      ))}
    </dl>
  );
}

function relTime(ts: string, run: RunState | null): string {
  const t = ms(ts);
  const start = ms(run?.startedAt);
  if (t === null) return '';
  if (start !== null && t >= start - 60_000) return `${t < start ? '−' : '+'}${formatDuration(Math.abs(t - start))}`;
  return new Date(t).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' });
}

function Timeline({ items, run, empty }: { items: ComponentAction[]; run: RunState | null; empty: string }) {
  const MAX = 9;
  const shown = items.length > MAX ? items.slice(items.length - MAX) : items;
  return (
    <section className="hc-section">
      <h4>
        Across this run <span>{items.length ? `${items.length} action${items.length > 1 ? 's' : ''}` : ''}</span>
      </h4>
      {shown.length === 0 ? (
        <p className="hc-empty">{empty}</p>
      ) : (
        <ol className="hc-timeline">
          {items.length > MAX && <li className="hc-more">{items.length - MAX} earlier</li>}
          {shown.map((a, i) => (
            <li key={`${a.ts}-${i}`} data-tone={a.tone} data-current={a.current || undefined} data-source={a.source}>
              <time>{relTime(a.ts, run)}</time>
              <span className="hc-tl-label">
                {a.label}
                {a.current && <em className="hc-now">now</em>}
                {a.source === 'step' && a.status && a.status !== 'running' && <small className="hc-tl-status"> · {a.status}</small>}
              </span>
            </li>
          ))}
        </ol>
      )}
    </section>
  );
}

function actions(view: View, m: ComponentMatcher, extraObserved?: (o: ObservedAction) => boolean): ComponentAction[] {
  const observed = extraObserved ? view.observed.map((o) => (extraObserved(o) ? { ...o, component: m.id } : o)) : view.observed;
  return componentActions(m, view.run, observed);
}

function toneLabel(t: Tone, label: string) {
  return <StatusPill tone={t}>{label}</StatusPill>;
}

// ---------------------------------------------------------------------------

function renderBody(id: string, view: View): ReactNode {
  const [kind, ...rest] = id.split(':');
  const key = rest.join(':');
  switch (kind) {
    case 'pod':
      return <PodBody name={key} view={view} />;
    case 'es':
      return <EsBody name={key} view={view} />;
    case 'kb':
      return <KibanaBody view={view} />;
    case 'operator':
      return <OperatorBody view={view} />;
    case 'app':
      return <AppBody view={view} />;
    case 'snapshots':
      return <SnapshotBody view={view} />;
    case 'ingress':
      return <IngressBody view={view} />;
    case 'step':
      return <StepBody id={key} view={view} />;
    case 'actor':
      return <ActorBody actor={key} view={view} />;
    case 'k8s':
      return <K8sBody view={view} />;
    case 'ece':
      return <EceHoverBody subKey={key} view={view} />;
    default:
      return null;
  }
}

function findPod(state: FlowState, name: string): { es?: EsNode; pod?: PodState; cluster?: string } {
  for (const c of state.elasticsearch) {
    const n = allNodes(c).find((x) => x.name === name);
    if (n) return { es: n, pod: n, cluster: c.name };
  }
  const kp = state.kibana?.pods.find((p) => p.name === name);
  if (kp) return { pod: kp };
  return {};
}

function PodBody({ name, view }: { name: string; view: View }) {
  const { es, pod, cluster } = findPod(view.state, name);
  const c = view.state.elasticsearch.find((x) => x.name === cluster) ?? view.state.elasticsearch.find((x) => name.startsWith(`${x.name}-es-`));
  const visual = podVisual(es ?? pod ?? null, view.run);
  const queue = queueFor(c, name);
  const queueWaits: WaitReason[] = queue.map((q) => ({ kind: 'queue', text: q.name, status: q.status, detail: q.message, predicate: q.predicate, tone: q.predicate ? 'neutral' : 'info' }));
  const desired = c ? c.nodeSets.reduce((n, s) => n + s.desiredCount, 0) : 0;
  const order =
    c && desired >= 3
      ? upgradeOrder(c.nodeSets.map((s) => ({ name: s.name, roles: s.roles.length ? s.roles : (s.nodes[0]?.roles ?? []), count: Math.max(s.desiredCount, s.nodes.length), statefulSet: s.statefulSet })))
      : [];
  const pos = order.findIndex((o) => o.name === name);
  const items = actions(view, { id: `pod:${name}`, targets: [name] });
  const isKb = !es && !!pod;
  return (
    <>
      <Head
        mark={<Logo name={isKb ? 'kibana' : 'elasticsearch'} size={22} />}
        title={name}
        sub={isKb ? 'Kibana Pod' : `Elasticsearch node${c ? ` · ${c.name}` : ''}`}
        pill={toneLabel(visualTone(visual), VISUAL_LABEL[visual])}
      />
      <p className="hc-explain">{isKb ? COMPONENT_EXPLAIN.kibana : COMPONENT_EXPLAIN.esNode}</p>
      <Facts
        rows={[
          ['Image', pod ? <code>{pod.image.split('/').pop()}</code> : 'No Pod reported'],
          ['Reports', es ? (es.joined ? (es.esVersion ? `Elasticsearch ${es.esVersion}` : 'unknown') : 'nothing: not joined') : null],
          ['Roles', es ? es.roles.join(', ') || 'none' : null],
          ['Master', es?.isElectedMaster ? <span className="hc-crown"><Crown size={12} /> elected master</span> : null],
          ['Shards', es?.shards !== undefined ? String(es.shards) : null],
          ['Ready', pod ? (pod.ready ? 'yes' : 'no') : null],
          ['Restarts', pod && pod.restarts ? String(pod.restarts) : null],
          ['Reason', pod?.reason ? <code>{pod.reason}</code> : null],
          ['K8s node', pod?.k8sNode ?? null],
          ['Started', pod?.startedAt ? formatAgo(view.now - (ms(pod.startedAt) ?? view.now)) : null],
          ['Expected priority', pos >= 0 ? `${pos + 1} of ${order.length}: ${order[pos].reason}` : c && !isKb && desired < 3 ? 'all nodes together (fewer than three)' : null],
        ]}
      />
      {!isKb && (
        <section className="hc-section">
          <h4>
            Operator queue <span>{queue.length ? `${queue.length} entr${queue.length > 1 ? 'ies' : 'y'}` : ''}</span>
          </h4>
          {queue.length ? <WaitList waits={queueWaits} /> : <p className="hc-empty">This node is not in the operator's upgrade queue.</p>}
          <PredicateList reported={queue.map((q) => q.predicate).filter((x): x is string => !!x)} />
        </section>
      )}
      <Timeline items={items} run={view.run} empty="Nothing has happened to this Pod in this run yet." />
    </>
  );
}

function EsBody({ name, view }: { name: string; view: View }) {
  const c = view.state.elasticsearch.find((x) => x.name === name);
  if (!c) return null;
  const items = actions(view, { id: `es:${name}`, targets: [name] });
  const desired = c.nodeSets.reduce((n, s) => n + s.desiredCount, 0);
  return (
    <>
      <Head mark={<Logo name="elasticsearch" size={22} />} title={`Elasticsearch ${c.name}`} sub={c.namespace} pill={toneLabel(healthTone(c.health), c.health)} />
      <p className="hc-explain">{COMPONENT_EXPLAIN.esCluster}</p>
      {desired > 0 && desired < 3 && <p className="hc-explain hc-note">{COMPONENT_EXPLAIN.smallCluster}</p>}
      <Facts
        rows={[
          ['spec.version', <code>{c.specVersion}</code>],
          ['Reports', c.statusVersion ?? 'unknown'],
          ['Phase', c.phase],
          ['Nodes', `${c.availableNodes} available of ${desired}`],
          ['Shards', c.cluster ? `${c.cluster.activeShards} active · ${c.cluster.unassignedShards} unassigned · ${c.cluster.initializingShards} initializing` : null],
          ['Documents', c.docs !== undefined ? c.docs.toLocaleString('en') : null],
          ['Generation', c.generation !== undefined ? `${c.generation}${c.observedGeneration !== undefined ? ` (observed ${c.observedGeneration})` : ''}` : null],
        ]}
      />
      <section className="hc-section">
        <h4>Conditions</h4>
        {c.conditions.length === 0 ? (
          <p className="hc-empty">No conditions reported.</p>
        ) : (
          <ul className="hc-conds">
            {c.conditions.map((x) => (
              <li key={x.type} data-tone={conditionTone(x.type, x.status)}>
                <b>{x.type}</b> <span>{x.status}</span>
                {x.status !== 'True' && x.message && <small> — {x.message}</small>}
                {x.status !== 'True' && BENIGN_CONDITIONS[x.type] && <small className="hc-benign"> — {BENIGN_CONDITIONS[x.type]}</small>}
              </li>
            ))}
          </ul>
        )}
      </section>
      <Timeline items={items} run={view.run} empty="No action on this cluster in this run yet." />
    </>
  );
}

function KibanaBody({ view }: { view: View }) {
  const kb = view.state.kibana;
  if (!kb) return null;
  const items = actions(view, { id: `kb:${kb.name}`, targets: [kb.name], prefixes: [`${kb.name}-kb-`], actors: ['kibana'] }, (o) => o.component.startsWith(`pod:${kb.name}-kb-`));
  const held = kibanaWaitingOnEs(view.state, view.run);
  const expectation = kibanaExpectation(view.state, view.run);
  return (
    <>
      <Head mark={<Logo name="kibana" size={22} />} title={`Kibana ${kb.name}`} sub={kb.namespace} pill={toneLabel(healthTone(kb.health), kb.health)} />
      <p className="hc-explain">{COMPONENT_EXPLAIN.kibana}</p>
      <Facts
        rows={[
          ['spec.version', <code>{kb.specVersion}</code>],
          ['Reports', kb.statusVersion ?? 'unknown'],
          ['Pods', kb.pods.length ? null : 'none reported'],
          ...kb.pods.map((p): [string, ReactNode] => [p.name.replace(`${kb.name}-kb-`, 'pod '), `${VISUAL_LABEL[podVisual(p, view.run)]} · ${p.version ?? 'version unknown'}${p.reason ? ` · ${p.reason}` : ''}`]),
          ['Waiting on ES', held ? `yes: ${held.message}` : null],
        ]}
      />
      {expectation && <p className="hc-explain hc-note">{expectation}</p>}
      <Timeline items={items} run={view.run} empty="No action on Kibana in this run yet." />
    </>
  );
}

function OperatorBody({ view }: { view: View }) {
  const op = view.state.operator;
  const items = actions(view, { id: 'operator', targets: ['elastic-operator'], actors: ['eck-operator'], noteActors: ['eck-operator'] }, (o) => o.component === 'operator');
  const waits = waitReasons(view.state, view.run);
  return (
    <>
      <Head mark={<Logo name="elastic" size={22} />} title="ECK operator" sub={op ? `${op.namespace}${op.installedBy ? ` · installed by ${op.installedBy}` : ''}` : 'not reported'} pill={op ? toneLabel(op.ready ? 'ok' : 'bad', op.ready ? 'Ready' : 'Not ready') : undefined} />
      <p className="hc-explain">{COMPONENT_EXPLAIN.operator}</p>
      <Facts rows={[['Version', op?.version ?? null], ['Pod', op?.pod?.name ?? null]]} />
      <section className="hc-section">
        <h4>Reported waits</h4>
        <WaitList waits={waits} />
      </section>
      <Timeline items={items} run={view.run} empty="The operator has not acted in this run yet." />
    </>
  );
}

function AppBody({ view }: { view: View }) {
  const app = view.state.app;
  const r = view.app;
  const totals = appTotals(app);
  const stats = app?.stats as { latency_ms?: { p50?: number; p95?: number; p99?: number } } | undefined;
  const items = actions(view, { id: 'app', targets: app ? [app.name] : ['search-demo'], actors: ['app'] });
  return (
    <>
      <Head mark={<ActorMark actor="app" size={22} />} title={app?.name ?? 'Search app'} sub={app?.namespace} pill={toneLabel(r.tone, r.label)} />
      <p className="hc-explain">{COMPONENT_EXPLAIN.app}</p>
      <Facts
        rows={[
          ['Replicas', app ? `${app.readyReplicas} ready of ${app.desiredReplicas}` : null],
          ['Traffic', app?.trafficMode ?? null],
          ['Since app start', totals ? `${totals.ok.toLocaleString('en')} ok · ${totals.retriedOk.toLocaleString('en')} ok after a retry · ${totals.failed.toLocaleString('en')} failed` : null],
          ['Recent window', r.rate !== null ? `${r.rate.toFixed(1)} ops/s${r.errPct !== null ? ` · ${r.errPct.toFixed(2)}% failed` : ''}` : app ? 'needs two readings' : null],
          ['Error limit', r.limitPct !== null ? `${r.limitPct}% (from the run's plan)` : app ? 'not declared by this run' : null],
          ['Latency', stats?.latency_ms ? `p50 ${stats.latency_ms.p50?.toFixed(0) ?? '?'} · p95 ${stats.latency_ms.p95?.toFixed(0) ?? '?'} · p99 ${stats.latency_ms.p99?.toFixed(0) ?? '?'} ms` : null],
        ]}
      />
      <Timeline items={items} run={view.run} empty="The app has not been touched in this run." />
    </>
  );
}

function SnapshotBody({ view }: { view: View }) {
  const s = view.state.snapshots;
  const r = readSnapshot(view.state, view.run, view.now);
  const items = actions(view, { id: 'snapshots', targets: ['minio', s?.repository ?? 'minio-s3'], actors: ['minio'], stepPattern: /snapshot|restore/i });
  return (
    <>
      <Head mark={<Logo name="minio" size={22} />} title="Snapshot repository" sub={s?.repository ?? undefined} pill={toneLabel(r.tone, r.label)} />
      <p className="hc-explain">{COMPONENT_EXPLAIN.snapshots}</p>
      <Facts
        rows={[
          ['Snapshots', s ? String(s.count) : null],
          ['Latest', s?.latest ? <code>{s.latest.name}</code> : null],
          ['State', s?.latest?.state ?? null],
          ['Indices', s?.latest ? String(s.latest.indices) : null],
          ['Finished', s?.latest?.endTime ? formatAgo(view.now - (ms(s.latest.endTime) ?? view.now)) : null],
        ]}
      />
      <Timeline items={items} run={view.run} empty="No snapshot activity in this run yet." />
    </>
  );
}

function IngressBody({ view }: { view: View }) {
  const ing = view.state.ingress;
  const items = actions(view, { id: 'ingress', targets: ['ingress-nginx'], actors: ['ingress'] });
  return (
    <>
      <Head mark={<ActorMark actor="ingress" size={22} />} title="Ingress" sub={ing?.className ?? undefined} pill={ing ? toneLabel(ing.controllerReady ? 'ok' : 'bad', ing.controllerReady ? 'Ready' : 'Not ready') : undefined} />
      <p className="hc-explain">{COMPONENT_EXPLAIN.ingress}</p>
      <Facts rows={(ing?.hosts ?? []).map((h): [string, ReactNode] => [h.host, h.service])} />
      <Timeline items={items} run={view.run} empty="Ingress is not changed by this run." />
    </>
  );
}

function K8sBody({ view }: { view: View }) {
  const c = view.state.cluster;
  return (
    <>
      <Head mark={<Logo name="kubernetes" size={22} />} title={c?.name ?? 'Kubernetes'} sub={c?.context} />
      <p className="hc-explain">The Kubernetes cluster the flow runs on. The StatefulSet controller recreates deleted Elasticsearch Pods; the Deployment controller manages Kibana and the app.</p>
      <Facts rows={(c?.nodes ?? []).map((n): [string, ReactNode] => [n.name, `${n.role} · ${n.ready ? 'Ready' : 'NotReady'}`])} />
    </>
  );
}

function StepBody({ id, view }: { id: string; view: View }) {
  const eceStep = view.state.ece?.steps.find((x) => x.id === id);
  if (eceStep && (!view.run || isEceFlow(view.flow, view.state, view.run))) {
    const ece = deriveEceView(view.state, view.run, view.now);
    const derived = ece.steps.find((x) => x.id === id);
    const label = derived?.label ?? eceStep.label;
    return (
      <>
        <Head
          mark={<ActorMark actor={eceStep.actor} size={22} />}
          title={label}
          sub={`${actorLabel(eceStep.actor)} → ${eceStep.resource}`}
          pill={<StatusPill tone={stepTone(eceStep.status)}>{eceStep.status === 'ok' ? 'done' : eceStep.status}</StatusPill>}
        />
        <p className="hc-explain">{ECE_EXPLAIN.planChange}</p>
        <Facts
          rows={[
            ['Raw step_id', <code>{eceStep.id}</code>],
            ['Known step', eceStep.known ? 'yes (in ECE_STEP_TABLE)' : 'no (safe fallback label)'],
            ['Phase', <code>{eceStep.phase}</code>],
            ['Stage', eceStep.stage ?? null],
            ['Took', derived?.durationMs !== null && derived?.durationMs !== undefined ? formatDuration(derived.durationMs) : null],
            ['Detail', eceStep.detail ?? null],
          ]}
        />
      </>
    );
  }
  const run = view.run;
  const s = run?.steps.find((x) => x.id === id);
  if (!s || !run) return null;
  const explain = stepExplain(s);
  const dur = s.startedAt ? (ms(s.endedAt) ?? view.now) - (ms(s.startedAt) ?? view.now) : null;
  return (
    <>
      <Head
        mark={<ActorMark actor={s.actor} size={22} />}
        title={s.title}
        sub={`${actorLabel(s.actor)}${s.target ? ` → ${s.target}` : ''}`}
        pill={<StatusPill tone={s.expect === 'failed' && s.status === 'failed' ? 'warn' : stepTone(s.status)}>{s.expect === 'failed' && s.status === 'failed' ? 'failed as expected' : s.status}</StatusPill>}
      />
      {explain && (
        <section className="hc-section">
          <h4>What and why (from the plan)</h4>
          <p className="hc-explain hc-explain-strong">{explain}</p>
        </section>
      )}
      <Facts
        rows={[
          ['Command', s.command ? <code className="hc-cmd">{s.command}</code> : null],
          ['Plan', s.expect === 'failed' ? 'this step is expected to fail' : null],
          ['Result', s.detail ?? null],
          ['Started', s.startedAt ? relTime(s.startedAt, run) : s.status === 'skipped' ? null : 'not yet'],
          ['Took', dur !== null && s.status !== 'pending' ? formatDuration(dur) : null],
        ]}
      />
      {s.notes.length > 0 && (
        <section className="hc-section">
          <h4>
            Notes <span>{s.notes.length}</span>
          </h4>
          <ol className="hc-timeline">
            {s.notes.slice(-8).map((n, i) => (
              <li key={i} data-tone="neutral">
                <time>{relTime(n.ts, run)}</time>
                <span className="hc-tl-label">
                  {n.actor && n.actor !== s.actor && <b>{actorLabel(n.actor)}: </b>}
                  {n.detail}
                </span>
              </li>
            ))}
          </ol>
        </section>
      )}
    </>
  );
}

function ActorBody({ actor, view }: { actor: string; view: View }) {
  const info = actorInfo(actor);
  const items = actions(view, { id: `actor:${actor}`, targets: [], actors: [actor as Actor], noteActors: [actor as Actor] });
  return (
    <>
      <Head mark={<ActorMark actor={actor} size={22} />} title={info.label} sub={info.role} />
      <Timeline items={items} run={view.run} empty={`${info.label} has not acted in this run yet.`} />
    </>
  );
}

function EceHoverBody({ subKey, view }: { subKey: string; view: View }) {
  const ece = deriveEceView(view.state, view.run, view.now);
  if (subKey === 'api') {
    const items = actions(view, { id: 'ece:api', targets: [], actors: ['ece-api'] });
    return (
      <>
        <Head
          mark={<Logo name="elastic" size={22} />}
          title="ECE API"
          sub={ece.deploymentName}
          pill={<StatusPill tone={ece.healthy ? 'ok' : 'bad'}>{ece.healthy ? 'healthy' : 'unhealthy'}</StatusPill>}
        />
        <p className="hc-explain">{ECE_EXPLAIN.planChange}</p>
        <p className="hc-explain">{ECE_EXPLAIN.growThenShrink}</p>
        <Facts
          rows={[
            ['Plan status', ece.planStatus],
            ['Phase', <code>{ece.phase}</code>],
            ['Hop kind', ece.hopKind ?? '—'],
            ['Plan attempt', ece.planAttemptId ? <code>{ece.planAttemptId}</code> : '—'],
            ['Region', ece.region ?? '—'],
          ]}
        />
        <Timeline items={items} run={view.run} empty="No ECE API state transitions recorded yet." />
      </>
    );
  }
  if (subKey === 'kb') {
    return (
      <>
        <Head
          mark={<Logo name="kibana" size={22} />}
          title={`Kibana ${ece.kibana?.refId ?? 'main-kibana'}`}
          sub="ECE managed Kibana"
          pill={<StatusPill tone={ece.kibana?.healthy ?? ece.healthy ? 'ok' : 'bad'}>{(ece.kibana?.healthy ?? ece.healthy) ? 'healthy' : 'unhealthy'}</StatusPill>}
        />
        <p className="hc-explain">ECE upgrades Kibana after Elasticsearch reports healthy on the target version.</p>
        <Facts
          rows={[
            ['Live version', ece.kibanaVersion ?? 'unknown'],
            ['Target version', ece.kibanaTargetVersion ?? ece.kibanaVersion ?? '—'],
            ['Zones', String(ece.kibana?.zoneCount ?? 1)],
          ]}
        />
      </>
    );
  }
  if (subKey === 'traffic' && ece.traffic) {
    return (
      <>
        <Head
          mark={<ActorMark actor="app" size={22} />}
          title="ECE traffic probe"
          sub={`mode: ${ece.traffic.mode ?? 'unknown'}`}
          pill={<StatusPill tone={ece.traffic.err > 0 ? 'warn' : 'ok'}>{ece.traffic.mode ?? 'active'}</StatusPill>}
        />
        <p className="hc-explain">{ECE_EXPLAIN.traffic}</p>
        <Facts
          rows={[
            ['Total OK', ece.traffic.ok.toLocaleString('en')],
            ['Total Errors', ece.traffic.err.toLocaleString('en')],
            ['Reads', `${ece.traffic.readsOk} ok · ${ece.traffic.readsErr} err`],
            ['Writes', `${ece.traffic.writesOk} ok · ${ece.traffic.writesErr} err`],
            ['Failed window', ece.traffic.failedWindowText],
          ]}
        />
      </>
    );
  }
  if (subKey.startsWith('zone:')) {
    const zName = subKey.slice(5);
    const z = ece.zones.find((x) => x.zone === zName);
    if (!z) return null;
    const items = actions(view, { id: `ece:zone:${zName}`, targets: [zName] });
    return (
      <>
        <Head
          mark={<ActorMark actor="ece-allocator" size={22} />}
          title={`Availability zone ${z.zone}`}
          sub={z.allocatorIds.join(', ') || 'allocator'}
          pill={<StatusPill tone={z.healthy ? 'ok' : 'warn'}>{z.visualLabel}</StatusPill>}
        />
        <p className="hc-explain">{ECE_EXPLAIN.zones}</p>
        <Facts
          rows={[
            ['Healthy', z.healthy ? 'yes' : 'no'],
            ['Allocators', z.allocatorIds.join(', ') || '—'],
            ['Elasticsearch', `${z.esInstances.length} container${z.esInstances.length === 1 ? '' : 's'}`],
            ['Kibana', `${z.kbInstances.length} container${z.kbInstances.length === 1 ? '' : 's'}`],
          ]}
        />
        <Timeline items={items} run={view.run} empty="No zone changes recorded yet." />
      </>
    );
  }
  if (subKey.startsWith('inst:')) {
    const instName = subKey.slice(5);
    const inst = ece.zones.flatMap((z) => z.instances).find((x) => x.name === instName);
    if (!inst) return null;
    return (
      <>
        <Head
          mark={<Logo name={inst.resource === 'kibana' ? 'kibana' : 'elasticsearch'} size={22} />}
          title={inst.name}
          sub={`${inst.resource} · ${inst.zone}`}
          pill={<StatusPill tone={inst.running && inst.healthy ? 'ok' : inst.maintenanceMode ? 'warn' : 'info'}>{inst.running && inst.healthy ? 'healthy' : inst.maintenanceMode ? 'maintenance' : 'starting'}</StatusPill>}
        />
        <p className="hc-explain">{ECE_EXPLAIN.growThenShrink}</p>
        <Facts
          rows={[
            ['Version', inst.version ?? 'unknown'],
            ['Zone', <code>{inst.zone}</code>],
            ['Allocator', inst.allocatorId ?? '—'],
            ['Memory', inst.memoryMb !== null ? `${inst.memoryMb} MB` : null],
            ['Roles', inst.roles.join(', ') || null],
            ['Running', inst.running ? 'yes' : 'no'],
            ['Healthy', inst.healthy ? 'yes' : 'no'],
            ['Maintenance', inst.maintenanceMode ? 'yes' : 'no'],
          ]}
        />
      </>
    );
  }
  return null;
}

/** The ten predicates the operator checks before deleting a Pod; the ones reported for this node are marked. */
function PredicateList({ reported }: { reported: string[] }) {
  return (
    <details className="hc-preds">
      <summary>All upgrade predicates ({Object.keys(PREDICATES).length})</summary>
      <ul>
        {Object.entries(PREDICATES).map(([name, text]) => (
          <li key={name} data-reported={reported.includes(name) || undefined}>
            <code>{name}</code>
            {reported.includes(name) && <b> reported for this node</b>}
            <small>{text}</small>
          </li>
        ))}
      </ul>
    </details>
  );
}

export function stepTone(s: string): Tone {
  if (s === 'ok') return 'ok';
  if (s === 'failed') return 'bad';
  if (s === 'rolled-back') return 'warn';
  if (s === 'running') return 'info';
  return 'neutral';
}
