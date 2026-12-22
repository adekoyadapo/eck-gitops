import { memo, useLayoutEffect, useMemo, useRef, useState, type RefObject } from 'react';
import { AnimatePresence, motion } from 'motion/react';
import { Crown, LoaderCircle, TriangleAlert } from 'lucide-react';
import type { ElasticsearchState, EsNode, FlowState, NodeSetState, PodState, RunState } from '../contract.ts';
import {
  allNodes,
  focusCluster,
  healthTone,
  kibanaPhrase,
  nodeOnTarget,
  nodeSlots,
  podVisual,
  progressTarget,
  readSnapshot,
  visualTone,
  VISUAL_LABEL,
  type AppReading,
  type NodeVisual,
} from '../lib/derive.ts';
import { kibanaWaitingOnEs, waitReasons } from '../lib/explain.ts';
import { EceView } from './EceView.tsx';
import { isEceFlow } from '../lib/actors.ts';
import { upgradeOrder } from '../lib/topology.ts';
import { useView } from '../view.ts';
import { StatusPill, VersionChip, WaitList } from './bits.tsx';
import { useHover } from './hover.tsx';
import { ActorMark, Logo } from './Logo.tsx';

const PROGRESS: Partial<Record<NodeVisual, number>> = {
  terminating: 14,
  absent: 30,
  pending: 44,
  pulling: 62,
  starting: 82,
};

function shortName(es: string, pod: string): string {
  return pod.startsWith(`${es}-es-`) ? pod.slice(es.length + 4) : pod;
}

interface TileProps {
  esName: string;
  name: string;
  node: EsNode | null;
  visual: NodeVisual;
  /** Version the node must report to count for this run; null when any version counts. */
  target: string | null;
  order: number | null;
  upgrading: boolean;
  active: boolean;
}

const NodeTile = memo(function NodeTile({ esName, name, node, visual, target, order, upgrading, active }: TileProps) {
  const hover = useHover(`pod:${name}`);
  const progress = PROGRESS[visual];
  // Coloured only once the node has joined and reports the version itself; an image alone proves nothing.
  const onTarget = !!node && nodeOnTarget(node, target);
  const shown = node ? (node.joined && node.esVersion ? node.esVersion : node.version) : null;
  const chipTitle = node ? `image ${node.version ?? 'unknown'} · reports ${node.joined ? (node.esVersion ?? 'unknown') : 'nothing (not joined)'}` : 'No Pod reported';
  const bad = visual === 'image-error' || visual === 'crashloop' || visual === 'failed';
  return (
    <div
      className="node"
      data-visual={visual}
      data-tone={visualTone(visual)}
      data-elected={node?.isElectedMaster || undefined}
      data-target={onTarget || undefined}
      data-active={active || undefined}
      aria-label={`${name}: ${VISUAL_LABEL[visual]}, ${chipTitle}${node?.isElectedMaster ? ', elected master' : ''}`}
      {...hover}
    >
      <div className="node-top">
        <span className="node-name">{shortName(esName, name)}</span>
        {node?.isElectedMaster && (
          <span className="node-crown" title="Elected master">
            <Crown size={14} aria-hidden="true" />
          </span>
        )}
        {upgrading && order !== null && !onTarget && (
          <span className="node-order" title={`Expected priority ${order}; predicates can defer a node`}>
            {order}
          </span>
        )}
      </div>
      <div className="node-mid">
        <span className="node-version">
          <AnimatePresence mode="popLayout" initial={false}>
            <motion.span key={shown ?? 'none'} initial={{ rotateX: -90, opacity: 0 }} animate={{ rotateX: 0, opacity: 1 }} exit={{ rotateX: 90, opacity: 0 }} transition={{ duration: 0.35 }}>
              <VersionChip version={shown ?? '—'} target={onTarget} title={chipTitle} />
            </motion.span>
          </AnimatePresence>
        </span>
        <span className="node-state" title={VISUAL_LABEL[visual]}>
          {bad ? <TriangleAlert size={12} aria-hidden="true" /> : progress !== undefined ? <LoaderCircle size={12} className="spin" aria-hidden="true" /> : <i className="node-dot" aria-hidden="true" />}
          <span>{VISUAL_LABEL[visual]}</span>
        </span>
      </div>
      <div className="node-foot">
        <span title={node?.k8sNode ?? undefined}>{node?.k8sNode?.replace(/^.*-(agent|server)-/, '$1-') ?? '—'}</span>
        {node?.shards !== undefined && <span>{node.shards} shards</span>}
      </div>
      <div className="node-bar" aria-hidden="true">
        <i style={{ width: `${bad ? 100 : (progress ?? (visual === 'rejoined' ? 100 : 0))}%` }} />
      </div>
    </div>
  );
});

function isActive(n: EsNode | null, queued: Set<string>, name: string): boolean {
  if (queued.has(name)) return true;
  if (!n) return true;
  return n.lifecycle !== 'running' || !n.ready || !n.joined;
}

function NodeSetGroup({ es, set, run, orderOf, upgrading, queued }: { es: ElasticsearchState; set: NodeSetState; run: RunState | null; orderOf: Map<string, number>; upgrading: boolean; queued: Set<string> }) {
  const slots = nodeSlots(set);
  const target = progressTarget(es, run).version;
  const roles = set.roles.length ? set.roles : (set.nodes[0]?.roles ?? []);
  return (
    <div className="nodeset">
      <div className="nodeset-head">
        <b>{set.name}</b>
        <span className="nodeset-count">×{set.desiredCount}</span>
        <span className="nodeset-roles">{roles.join(' · ') || 'no roles'}</span>
      </div>
      <div className="nodeset-nodes">
        {slots.map((s) => (
          <NodeTile
            key={s.key}
            esName={es.name}
            name={s.name}
            node={s.node}
            visual={podVisual(s.node, run)}
            target={target}
            order={orderOf.get(s.name) ?? null}
            upgrading={upgrading}
            active={isActive(s.node, queued, s.name)}
          />
        ))}
      </div>
    </div>
  );
}

function EsCard({ es, run, focused }: { es: ElasticsearchState; run: RunState | null; focused: boolean }) {
  const hover = useHover(`es:${es.name}`);
  const upgrading = allNodes(es).some((n) => n.version !== es.specVersion) || es.nodeSets.some((s) => s.nodes.length < s.desiredCount) || es.upgradeInProgress.length > 0;
  const orderOf = useMemo(() => {
    const order = upgradeOrder(es.nodeSets.map((s) => ({ name: s.name, roles: s.roles.length ? s.roles : (s.nodes[0]?.roles ?? []), count: Math.max(s.desiredCount, s.nodes.length), statefulSet: s.statefulSet })));
    return new Map(order.map((o, i) => [o.name, i + 1]));
  }, [es.nodeSets]);
  const multi = es.nodeSets.length > 1;
  const queued = useMemo(() => new Set(es.upgradeInProgress.filter((u) => !u.predicate).map((u) => u.name)), [es.upgradeInProgress]);
  return (
    <div className="card escard" data-focused={focused || undefined} data-anchor={`es:${es.name}`} data-multi={multi || undefined}>
      <div className="card-head" {...hover}>
        <Logo name="elasticsearch" size={20} />
        <span className="card-title">
          {es.name}
          <small>{es.namespace}</small>
        </span>
        <span className="escard-versions">
          <span className="lbl">spec</span>
          <VersionChip version={es.specVersion} target />
          {es.statusVersion && es.statusVersion !== es.specVersion && (
            <>
              <span className="lbl">reports</span>
              <VersionChip version={es.statusVersion} />
            </>
          )}
        </span>
        <StatusPill tone={healthTone(es.health)}>{es.health}</StatusPill>
        {es.phase && <span className="phase">{es.phase}</span>}
      </div>
      <div className="nodesets">
        {es.nodeSets.map((s) => (
          <NodeSetGroup key={s.name} es={es} set={s} run={run} orderOf={orderOf} upgrading={upgrading} queued={queued} />
        ))}
      </div>
    </div>
  );
}

function OperatorCard({ state, run, acting }: { state: FlowState; run: RunState | null; acting: boolean }) {
  const hover = useHover('operator');
  const op = state.operator;
  const waits = waitReasons(state, run);
  return (
    <div className="card opcard" data-anchor="operator" data-acting={acting || undefined} {...hover}>
      <div className="card-head">
        <span className="opcard-mark">
          <Logo name="elastic" size={22} />
          {acting && <i className="opcard-ring" aria-hidden="true" />}
        </span>
        <span className="card-title">
          ECK operator
          <small>{op?.version ? `${op.version}${op.installedBy ? ` · ${op.installedBy}` : ''}` : 'not reported'}</small>
        </span>
      </div>
      <div className="opcard-waits">
        <span className="lbl">Reported waits</span>
        <WaitList waits={waits} compact max={3} />
      </div>
    </div>
  );
}

function PodMini({ pod, run }: { pod: PodState; run: RunState | null }) {
  const hover = useHover(`pod:${pod.name}`);
  const v = podVisual(pod, run);
  return (
    <div className="podmini" data-visual={v} data-tone={visualTone(v)} {...hover}>
      <VersionChip version={pod.version} />
      <span>{VISUAL_LABEL[v]}</span>
    </div>
  );
}

function KibanaCard({ state, run }: { state: FlowState; run: RunState | null }) {
  const hover = useHover(state.kibana ? `kb:${state.kibana.name}` : 'kb:none');
  const kb = state.kibana;
  if (!kb) return null;
  const held = kibanaWaitingOnEs(state, run);
  const phrase = kibanaPhrase(kb);
  return (
    <div className="card svccard" data-anchor="kb">
      <div className="card-head" {...hover}>
        <Logo name="kibana" size={20} />
        <span className="card-title">
          Kibana {kb.name}
          <small>
            spec {kb.specVersion} · reports {kb.statusVersion ?? 'unknown'}
          </small>
        </span>
      </div>
      <div className="svc-status">
        <StatusPill tone={healthTone(kb.health)}>{kb.health}</StatusPill>
        {held ? <span className="svc-detail" title={held.message}>Waiting on Elasticsearch (ECK event)</span> : phrase && <span className="svc-detail">{phrase}</span>}
      </div>
      <div className="podminis">
        {kb.pods.length === 0 ? <span className="muted">No Kibana Pod reported</span> : kb.pods.map((p) => <PodMini key={p.name} pod={p} run={run} />)}
      </div>
    </div>
  );
}

function AppCard({ state, r }: { state: FlowState; r: AppReading }) {
  const hover = useHover('app');
  return (
    <div className="card svccard" data-anchor="app" {...hover}>
      <div className="card-head">
        <ActorMark actor="app" size={20} />
        <span className="card-title">
          {state.app?.name ?? 'Search app'}
          <small>{state.app ? `${state.app.readyReplicas}/${state.app.desiredReplicas} ready` : 'not reported'}</small>
        </span>
      </div>
      <div className="svc-status">
        <StatusPill tone={r.tone}>{r.label}</StatusPill>
        <span className="svc-detail">{r.detail}</span>
      </div>
    </div>
  );
}

function SnapshotCard({ state, run, now }: { state: FlowState; run: RunState | null; now: number }) {
  const hover = useHover('snapshots');
  const r = readSnapshot(state, run, now);
  return (
    <div className="card svccard" data-anchor="snapshots" {...hover}>
      <div className="card-head">
        <Logo name="minio" size={20} />
        <span className="card-title">
          Snapshots
          <small>{state.snapshots?.repository ?? 'repository not reported'}</small>
        </span>
      </div>
      <div className="svc-status">
        <StatusPill tone={r.tone}>{r.label}</StatusPill>
        <span className="svc-detail">{r.detail}</span>
      </div>
      {state.snapshots?.latest && <code className="svc-code">{state.snapshots.latest.name}</code>}
    </div>
  );
}

function IngressChip({ state }: { state: FlowState }) {
  const hover = useHover('ingress');
  const ing = state.ingress;
  if (!ing) return null;
  return (
    <span className="chip" data-tone={ing.controllerReady ? 'ok' : 'bad'} {...hover}>
      <ActorMark actor="ingress" size={14} /> ingress · {ing.hosts.length} host{ing.hosts.length === 1 ? '' : 's'}
    </span>
  );
}

function K8sChip({ state }: { state: FlowState }) {
  const hover = useHover('k8s');
  const c = state.cluster;
  return (
    <span className="cluster-name" {...hover}>
      <Logo name="kubernetes" size={20} />
      <b>{c?.name ?? 'Kubernetes cluster'}</b>
      {c && (
        <small>
          {c.nodes.filter((n) => n.ready).length}/{c.nodes.length} nodes ready
        </small>
      )}
    </span>
  );
}

// ---------------------------------------------------------------------------
// Wires between cards, drawn in the gutters.

interface Wire {
  id: string;
  from: string;
  to: string;
  kind: 'control' | 'traffic' | 'data' | 'snapshot';
  active: boolean;
  tone?: 'bad' | 'warn';
}

function Wires({ wires, container }: { wires: Wire[]; container: RefObject<HTMLDivElement | null> }) {
  const [paths, setPaths] = useState<{ id: string; d: string; w: Wire }[]>([]);
  const [size, setSize] = useState({ w: 0, h: 0 });
  const wireKey = JSON.stringify(wires);
  useLayoutEffect(() => {
    const root = container.current;
    if (!root) return;
    const measure = () => {
      const base = root.getBoundingClientRect();
      const box = (k: string) => root.querySelector<HTMLElement>(`[data-anchor="${CSS.escape(k)}"]`)?.getBoundingClientRect();
      const out: { id: string; d: string; w: Wire }[] = [];
      for (const w of JSON.parse(wireKey) as Wire[]) {
        const a = box(w.from);
        const b = box(w.to);
        if (!a || !b) continue;
        const ltr = a.right <= b.left;
        const x1 = (ltr ? a.right : a.left) - base.left;
        const x2 = (ltr ? b.left : b.right) - base.left;
        const y1 = Math.min(a.top + 34, a.top + a.height / 2) - base.top;
        const y2 = Math.min(b.top + b.height / 2, b.top + 30) - base.top;
        const mx = (x1 + x2) / 2;
        out.push({ id: w.id, w, d: `M${x1},${y1} C${mx},${y1} ${mx},${y2} ${x2},${y2}` });
      }
      setSize((s) => (s.w === base.width && s.h === base.height ? s : { w: base.width, h: base.height }));
      setPaths((prev) => (JSON.stringify(prev.map((p) => [p.d, p.w.active, p.w.tone])) === JSON.stringify(out.map((p) => [p.d, p.w.active, p.w.tone])) ? prev : out));
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(root);
    for (const el of root.querySelectorAll('[data-anchor]')) ro.observe(el);
    return () => ro.disconnect();
  }, [wireKey, container]);
  return (
    <svg className="wires" width={size.w} height={size.h} aria-hidden="true">
      {paths.map((p) => (
        <g key={p.id} data-kind={p.w.kind} data-active={p.w.active || undefined} data-tone={p.w.tone}>
          <path d={p.d} className="wire-base" />
          <path d={p.d} className="wire-flow" />
        </g>
      ))}
    </svg>
  );
}

export function ClusterView() {
  const { flow, state, run } = useView();
  if (isEceFlow(flow, state, run)) return <EceView />;
  return <EckClusterView />;
}

function EckClusterView() {
  const { state, run, now, events, app, replay } = useView();
  const gridRef = useRef<HTMLDivElement>(null);
  const focus = focusCluster(state, run);
  const lastActor = useMemo(() => {
    for (let i = events.length - 1; i >= 0; i--) if (events[i].actor) return events[i].actor;
    return null;
  }, [events]);
  const operatorActing =
    run?.status === 'running' &&
    (lastActor === 'eck-operator' || state.elasticsearch.some((e) => e.phase === 'ApplyingChanges') || (state.kibana?.pods.some((p) => p.lifecycle !== 'running') ?? false));
  const snapRunning = state.snapshots?.latest?.state === 'IN_PROGRESS' || (run?.steps.some((s) => s.status === 'running' && /restore|snapshot/i.test(s.id)) ?? false);

  const wires: Wire[] = [];
  for (const es of state.elasticsearch) wires.push({ id: `op-${es.name}`, from: 'operator', to: `es:${es.name}`, kind: 'control', active: !!operatorActing && (es === focus || es.phase === 'ApplyingChanges') });
  if (focus) {
    if (state.kibana) wires.push({ id: 'kb', from: `es:${focus.name}`, to: 'kb', kind: 'data', active: state.kibana.pods.some((p) => p.ready), tone: state.kibana.health === 'red' ? 'bad' : undefined });
    if (state.app) wires.push({ id: 'app', from: `es:${focus.name}`, to: 'app', kind: 'traffic', active: app.status === 'serving' || app.status === 'degraded' || app.status === 'errors', tone: app.status === 'degraded' ? 'bad' : app.status === 'errors' ? 'warn' : undefined });
    if (state.snapshots) wires.push({ id: 'snap', from: `es:${focus.name}`, to: 'snapshots', kind: 'snapshot', active: snapRunning });
  }

  const noCluster = !state.cluster && state.elasticsearch.length === 0;
  return (
    <section className="panel cluster" aria-label="Cluster">
      <header className="cluster-head">
        <K8sChip state={state} />
        <IngressChip state={state} />
        <span className="cluster-legend" aria-hidden="true">
          <span data-k="control">operator control</span>
          <span data-k="traffic">app traffic</span>
          <span data-k="snapshot">snapshot</span>
        </span>
      </header>
      {noCluster ? (
        <div className="empty">
          <p>No cluster data.</p>
          <small>
            {replay?.source === 'recorded'
              ? 'This recording has the step events only; no cluster state was captured with it.'
              : (state.errors[0] ?? 'The bridge reports no flow cluster.')}
          </small>
        </div>
      ) : (
        <div className="cluster-grid" ref={gridRef}>
          <Wires wires={wires} container={gridRef} />
          <div className="col col-ops">
            <OperatorCard state={state} run={run} acting={!!operatorActing} />
          </div>
          <div className="col col-es" data-count={state.elasticsearch.length}>
            {state.elasticsearch.map((es) => (
              <EsCard key={es.name} es={es} run={run} focused={es === focus && state.elasticsearch.length > 1} />
            ))}
          </div>
          <div className="col col-svc">
            <KibanaCard state={state} run={run} />
            <AppCard state={state} r={app} />
            <SnapshotCard state={state} run={run} now={now} />
          </div>
        </div>
      )}
    </section>
  );
}
