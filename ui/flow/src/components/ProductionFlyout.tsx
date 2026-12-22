import { useEffect, useMemo, useRef, useState, type KeyboardEvent as ReactKeyboardEvent } from 'react';
import { motion } from 'motion/react';
import { Crown, Server, X } from 'lucide-react';
import type { ElasticsearchState, RunState } from '../contract.ts';
import { isEceFlow } from '../lib/actors.ts';
import { allNodes, focusCluster, nodeOnTarget, podVisual, progressTarget, VISUAL_LABEL, type NodeVisual } from '../lib/derive.ts';
import { deriveEceView } from '../lib/ece.ts';
import { ECE_EXPLAIN, PREDICATES } from '../lib/explain.ts';
import { PRODUCTION_TOPOLOGY, upgradeOrder, type OrderedNode, type TopoSet } from '../lib/topology.ts';
import { useView } from '../view.ts';
import { Logo } from './Logo.tsx';

interface NodeStatus {
  visual: NodeVisual;
  version: string | null;
  onTarget: boolean;
  elected: boolean;
}

function liveTopology(es: ElasticsearchState): TopoSet[] {
  return es.nodeSets.map((s) => ({
    name: s.name,
    roles: s.roles.length ? s.roles : (s.nodes[0]?.roles ?? []),
    count: Math.max(s.desiredCount, s.nodes.length),
    statefulSet: s.statefulSet,
  }));
}

/** Only what the cluster reports; a node with no Pod has no entry. */
export function statusMap(es: ElasticsearchState, run: RunState | null): Map<string, NodeStatus> {
  const target = progressTarget(es, run).version;
  const m = new Map<string, NodeStatus>();
  for (const n of allNodes(es)) {
    m.set(n.name, { visual: podVisual(n, run), version: n.esVersion, onTarget: nodeOnTarget(n, target), elected: n.isElectedMaster });
  }
  return m;
}

type PhaseId = 'before' | 'data' | 'masters' | 'kibana' | 'after';

const PHASES: { id: PhaseId; label: string; text: string }[] = [
  {
    id: 'before',
    label: 'Before',
    text: 'Check health and deprecations, confirm the images exist, and take a snapshot. Once a node has started on the new version it cannot be downgraded in place; the snapshot is the way back, and writes made after it are not in it.',
  },
  {
    id: 'data',
    label: 'Data nodes',
    text: `Expected first: ECK sorts master-ineligible Pods before master-eligible ones, highest ordinal first, and data tiers frozen → cold → warm → hot. ${PREDICATES.do_not_delete_pods_with_same_shards} Each node leaves, restarts on the new image and rejoins before the next is deleted (maxUnavailable 1 by default).`,
  },
  {
    id: 'masters',
    label: 'Master nodes',
    text: `Expected after the data nodes, ${PREDICATES.one_master_at_a_time.toLowerCase()} Dedicated masters hold no data shards, so restarting one moves no shards. The elected master is not kept for last: in the recorded major upgrade master-1 and then master-0 went down while elected, and another master took over each time.`,
  },
  {
    id: 'kibana',
    label: 'Kibana',
    text: 'A separate resource that ECK reconciles on its own, not a step in the Elasticsearch order. On a patch change ECK can replace it while Elasticsearch is still rolling; on a newer minor or major ECK holds it (a Delayed event) until Elasticsearch reports that version. A version change uses the Recreate strategy, so Kibana is briefly down however many Pods it has.',
  },
  {
    id: 'after',
    label: 'Verify',
    text: 'Verify every node reports the new version, health is green, and no workload index lost documents. Then return the app to normal traffic.',
  },
];

const WHY: { title: string; text: string; source: string }[] = [
  {
    title: 'Dedicated master nodes (3)',
    text: 'Masters hold no data shards, so restarting one moves no shards. With three master-eligible nodes the cluster keeps a voting majority while one restarts, and ECK restarts only one master at a time.',
    source: 'ECK upgrade predicate one_master_at_a_time; Elasticsearch docs on resilient clusters',
  },
  {
    title: 'Data nodes, at least one replica',
    text: `${PREDICATES.do_not_delete_pods_with_same_shards} With a replica, the other copy keeps serving while a node restarts.`,
    source: 'ECK upgrade predicates',
  },
  {
    title: 'One node at a time',
    text: 'The default change budget allows one unavailable Pod. When that budget is used, ECK may still restart a Pod that is already unhealthy, so a stuck Pod can be replaced.',
    source: 'ECK 3.6.0 upgrade_pods_deletion.go getAllowedDeletions; ECK nodes orchestration docs',
  },
  {
    title: 'Kibana (2 or more Pods)',
    text: 'More Pods help for configuration changes, which roll. A version change uses Recreate, so Kibana is briefly down regardless of the Pod count.',
    source: 'cloud-on-k8s kibana/driver.go getStrategyType',
  },
  {
    title: 'Operator',
    text: 'The operator is not in the data path. It decides the order and pace of the roll; Helm or Argo CD only change the spec.',
    source: 'ECK docs',
  },
];

const ECE_PHASES: { id: PhaseId; label: string; text: string }[] = [
  {
    id: 'before',
    label: 'Before',
    text: 'ECE validates the submitted deployment plan, checks stack upgrade rules and plugin compatibility, and runs snapshot-before-change so a pre-upgrade snapshot is stored before containers are touched.',
  },
  {
    id: 'data',
    label: 'Grow (Allocators)',
    text: `${ECE_EXPLAIN.growThenShrink} Candidate containers start across availability zones (zone-1, zone-2, zone-3) while the existing instances continue serving traffic.`,
  },
  {
    id: 'masters',
    label: 'Zone Roll',
    text: 'ECE updates master voting and routes shards onto the target-version containers zone by zone, verifying quorum (verify-non-split) and cluster health before retiring replaced containers.',
  },
  {
    id: 'kibana',
    label: 'Kibana',
    text: 'Once Elasticsearch reports healthy on the target version (wait-elasticsearch-version), ECE provisions target-version Kibana containers across zones and retires the previous Kibana instances.',
  },
  {
    id: 'after',
    label: 'Shrink & Verify',
    text: 'ECE clears maintenance mode, removes the retired containers from allocators (clean-up), releases the deployment plan lock, and records the completed attempt in plan history.',
  },
];

const ECE_WHY: { title: string; text: string; source: string }[] = [
  {
    title: '3 availability zones',
    text: 'Placing allocator hosts across three zones keeps master election quorum and shard replicas available while one zone drains and rolls.',
    source: 'docs/ece/UPGRADE_FLOW.md; ECE high-availability deployment architecture',
  },
  {
    title: 'Grow then shrink',
    text: ECE_EXPLAIN.growThenShrink,
    source: 'docs/ece/UPGRADE_FLOW.md (Grow/Allocate, Migration/Restart, Shrink/Cleanup phases)',
  },
  {
    title: 'Failed plan safety',
    text: ECE_EXPLAIN.failedPlan,
    source: 'docs/ece/PLAN_STEPS.md (§4 Failure Scenarios)',
  },
  {
    title: 'Control plane orchestration',
    text: ECE_EXPLAIN.planChange,
    source: 'docs/ece/UPGRADE_FLOW.md; ECE Deployments CRUD API',
  },
];

const FOCUSABLE = 'button:not([disabled]), [href], input, select, textarea, [tabindex]:not([tabindex="-1"])';

export function ProductionFlyout({ onClose }: { onClose: () => void }) {
  const view = useView();
  const panelRef = useRef<HTMLElement>(null);
  const closeRef = useRef<HTMLButtonElement>(null);
  const [phase, setPhase] = useState<PhaseId>('data');
  const eceMode = isEceFlow(view.flow, view.state, view.run);
  const es = focusCluster(view.state, view.run);
  const fromLive = !eceMode && view.mode === 'live' && (view.flow === 'helm' || view.flow === 'kubectl') && !!es && es.nodeSets.length > 0;
  const topo = useMemo(() => (fromLive && es ? liveTopology(es) : PRODUCTION_TOPOLOGY), [fromLive, es]);
  const order = useMemo(() => upgradeOrder(topo), [topo]);
  const status = fromLive && es ? statusMap(es, view.run) : null;
  const kb = fromLive ? view.state.kibana : null;

  // Focus moves into the dialog and goes back to whatever opened it when it closes (Escape included).
  // onClose is read through a ref: the parent passes a new function on every render.
  const closeFn = useRef(onClose);
  useEffect(() => {
    closeFn.current = onClose;
  }, [onClose]);
  useEffect(() => {
    const opener = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    closeRef.current?.focus();
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        closeFn.current();
      }
    };
    window.addEventListener('keydown', onKey);
    return () => {
      window.removeEventListener('keydown', onKey);
      opener?.focus();
    };
  }, []);

  const trapTab = (e: ReactKeyboardEvent<HTMLElement>) => {
    if (e.key !== 'Tab' || !panelRef.current) return;
    // Roving tabs carry tabindex -1, and Chrome can focus a scroll area; move focus ourselves among real tab stops.
    const items = [...panelRef.current.querySelectorAll<HTMLElement>(FOCUSABLE)].filter((el) => el.tabIndex >= 0 && el.getClientRects().length > 0);
    if (!items.length) return;
    e.preventDefault();
    const i = items.indexOf(document.activeElement as HTMLElement);
    const next = i === -1 ? (e.shiftKey ? items.length - 1 : 0) : (i + (e.shiftKey ? -1 : 1) + items.length) % items.length;
    items[next].focus();
  };

  const activePhases = eceMode ? ECE_PHASES : PHASES;
  const onPhaseKey = (e: ReactKeyboardEvent<HTMLDivElement>) => {
    const i = activePhases.findIndex((p) => p.id === phase);
    let next: number;
    if (e.key === 'ArrowRight') next = Math.min(activePhases.length - 1, i + 1);
    else if (e.key === 'ArrowLeft') next = Math.max(0, i - 1);
    else return;
    e.preventDefault();
    setPhase(activePhases[next].id);
    e.currentTarget.querySelectorAll<HTMLButtonElement>('[role="tab"]')[next]?.focus();
  };

  if (eceMode) {
    const ece = deriveEceView(view.state, view.run, view.now);
    const eceCurrent = ECE_PHASES.find((p) => p.id === phase)!;
    const zones = ece.zones.length > 0
      ? ece.zones.map((z) => ({ zone: z.zone, allocator: z.allocatorIds[0] ?? 'allocator', count: z.esInstances.length || 1, version: z.esInstances[0]?.version ?? ece.currentVersion }))
      : [
          { zone: 'zone-1', allocator: '10.0.1.4', count: 1, version: ece.currentVersion },
          { zone: 'zone-2', allocator: '10.0.1.2', count: 1, version: ece.currentVersion },
          { zone: 'zone-3', allocator: '10.0.1.3', count: 1, version: ece.currentVersion },
        ];
    return (
      <div className="flyout-backdrop" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
        <motion.aside
          ref={panelRef}
          className="flyout"
          role="dialog"
          aria-modal="true"
          aria-labelledby="flyout-title"
          onKeyDown={trapTab}
          initial={{ x: 40, opacity: 0 }}
          animate={{ x: 0, opacity: 1 }}
          transition={{ duration: 0.25, ease: 'easeOut' }}
        >
          <header className="flyout-head">
            <div>
              <h2 id="flyout-title">ECE production layout</h2>
              <p>Multi-zone Elastic Cloud Enterprise layout across availability zones and allocator hosts during a plan change.</p>
            </div>
            <span className="flyout-badge" data-live={(view.mode === 'live' && !!view.state.ece) || undefined}>
              {view.mode === 'live' && view.state.ece ? 'live ECE deployment' : 'ECE architecture'}
            </span>
            <button type="button" className="icon-btn" ref={closeRef} onClick={onClose} aria-label="Close production view">
              <X size={18} />
            </button>
          </header>
          <div className="flyout-body">
            <div className="prod-phases" role="tablist" aria-label="Phases of an ECE plan change" onKeyDown={onPhaseKey}>
              {ECE_PHASES.map((p) => (
                <button
                  type="button"
                  role="tab"
                  key={p.id}
                  id={`phase-${p.id}`}
                  aria-selected={p.id === phase}
                  aria-controls="phase-panel"
                  tabIndex={p.id === phase ? 0 : -1}
                  onClick={() => setPhase(p.id)}
                >
                  {p.label}
                </button>
              ))}
            </div>
            <p className="prod-phase-text" id="phase-panel" role="tabpanel" aria-labelledby={`phase-${phase}`}>
              {eceCurrent.text}
            </p>
            <div className="prod-diagram" data-phase={phase}>
              <div className="prod-col">
                <div className="prod-box prod-op">
                  <Logo name="elastic" size={20} />
                  <span>
                    <b>ECE API</b>
                    <small>validates &amp; orchestrates plan</small>
                  </span>
                </div>
                <div className="prod-box prod-kb" data-active={phase === 'kibana' || undefined}>
                  <Logo name="kibana" size={20} />
                  <span>
                    <b>Kibana × {ece.kibana?.instances.length || 2}</b>
                    <small>upgraded after Elasticsearch</small>
                  </span>
                </div>
              </div>
              <div className="prod-sets">
                {zones.map((z, idx) => (
                  <div className="prod-set" key={z.zone}>
                    <div className="prod-set-head">
                      <Server size={15} aria-hidden="true" />
                      <b>{z.zone}</b> · {z.allocator}
                      <span className="muted">{z.count} Elasticsearch container{z.count === 1 ? '' : 's'}</span>
                    </div>
                    <div className="prod-nodes">
                      <div className="prod-node" data-phase={(phase === 'data' || phase === 'masters') || undefined}>
                        <span className="prod-order">{idx + 1}</span>
                        <span className="prod-name">es-{z.zone}</span>
                        {z.version && <small>{z.version}</small>}
                      </div>
                    </div>
                  </div>
                ))}
              </div>
            </div>
            <h3>Why ECE upgrades this way</h3>
            <ul className="prod-why">
              {ECE_WHY.map((w) => (
                <li key={w.title}>
                  <b>{w.title}</b>
                  <p>{w.text}</p>
                  <small>Source: {w.source}</small>
                </li>
              ))}
            </ul>
          </div>
        </motion.aside>
      </div>
    );
  }

  const inPhase = (o: OrderedNode) => (phase === 'data' && !o.isMaster) || (phase === 'masters' && o.isMaster);
  const bySet = new Map<string, OrderedNode[]>();
  for (const o of order) bySet.set(o.set, [...(bySet.get(o.set) ?? []), o]);
  const current = PHASES.find((p) => p.id === phase)!;
  const kbLabel = fromLive ? (kb ? `Kibana ${kb.name} × ${kb.pods.length}` : 'No Kibana reported') : 'Kibana × 2';

  return (
    <div className="flyout-backdrop" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <motion.aside
        ref={panelRef}
        className="flyout"
        role="dialog"
        aria-modal="true"
        aria-labelledby="flyout-title"
        onKeyDown={trapTab}
        initial={{ x: 40, opacity: 0 }}
        animate={{ x: 0, opacity: 1 }}
        transition={{ duration: 0.25, ease: 'easeOut' }}
      >
        <header className="flyout-head">
          <div>
            <h2 id="flyout-title">Production layout</h2>
            <p>
              {fromLive && es
                ? `Your live Helm cluster ${es.name}, with the priority ECK is expected to follow when it restarts nodes.`
                : 'An illustrative production-style layout, with the priority ECK is expected to follow when it restarts nodes.'}
            </p>
          </div>
          <span className="flyout-badge" data-live={fromLive || undefined}>
            {fromLive ? 'live Helm cluster' : 'illustrative'}
          </span>
          <button type="button" className="icon-btn" ref={closeRef} onClick={onClose} aria-label="Close production view">
            <X size={18} />
          </button>
        </header>

        <div className="flyout-body">
          <div className="prod-phases" role="tablist" aria-label="Phases of an upgrade" onKeyDown={onPhaseKey}>
            {PHASES.map((p) => (
              <button
                type="button"
                role="tab"
                key={p.id}
                id={`phase-${p.id}`}
                aria-selected={p.id === phase}
                aria-controls="phase-panel"
                tabIndex={p.id === phase ? 0 : -1}
                onClick={() => setPhase(p.id)}
              >
                {p.label}
              </button>
            ))}
          </div>
          <p className="prod-phase-text" id="phase-panel" role="tabpanel" aria-labelledby={`phase-${phase}`}>
            {current.text}
          </p>

          <div className="prod-diagram" data-phase={phase}>
            <div className="prod-col">
              <div className="prod-box prod-op">
                <Logo name="elastic" size={20} />
                <span>
                  <b>ECK operator</b>
                  <small>decides order and pace</small>
                </span>
              </div>
              <div className="prod-box prod-kb" data-active={phase === 'kibana' || undefined}>
                <Logo name="kibana" size={20} />
                <span>
                  <b>{kbLabel}</b>
                  <small>separate resource · Recreate on version change</small>
                </span>
              </div>
            </div>
            <div className="prod-sets">
              {topo.map((s) => (
                <div className="prod-set" key={s.name}>
                  <div className="prod-set-head">
                    <Logo name="elasticsearch" size={16} />
                    <b>{s.name}</b> ×{s.count}
                    <span className="muted">{s.roles.join(' · ')}</span>
                  </div>
                  <div className="prod-nodes">
                    {(bySet.get(s.name) ?? [])
                      .slice()
                      .sort((a, b) => a.ordinal - b.ordinal)
                      .map((o) => {
                        const st = status?.get(o.name);
                        return (
                          <div className="prod-node" key={o.name} data-done={st?.onTarget || undefined} data-visual={st?.visual} data-phase={inPhase(o) || undefined}>
                            <span className="prod-order">{o.order}</span>
                            <span className="prod-name">{o.name.replace(/^.*-es-/, '')}</span>
                            {st?.elected && <Crown size={12} aria-label="elected master" />}
                            {status && <small>{!st ? 'no Pod reported' : st.onTarget ? st.version : VISUAL_LABEL[st.visual]}</small>}
                          </div>
                        );
                      })}
                  </div>
                </div>
              ))}
            </div>
          </div>

          <h3>Expected priority</h3>
          <p className="muted prod-note">A forecast from ECK&apos;s ordering rules, not a promise: predicates can defer a node, and Kibana is not part of this order.</p>
          <ol className="prod-order-list">
            {order.map((o) => {
              const st = status?.get(o.name);
              return (
                <li key={o.name} data-done={st?.onTarget || undefined} data-phase={inPhase(o) || undefined}>
                  <span className="prod-order">{o.order}</span>
                  <code>{o.name}</code>
                  <span className="muted">{o.reason}</span>
                  {status && <span className="prod-state">{!st ? 'no Pod reported' : st.onTarget ? `on ${st.version}` : VISUAL_LABEL[st.visual]}</span>}
                </li>
              );
            })}
          </ol>

          <h3>Why it is laid out this way</h3>
          <ul className="prod-why">
            {WHY.map((w) => (
              <li key={w.title}>
                <b>{w.title}</b>
                <p>{w.text}</p>
                <small>Source: {w.source}</small>
              </li>
            ))}
          </ul>
        </div>
      </motion.aside>
    </div>
  );
}
