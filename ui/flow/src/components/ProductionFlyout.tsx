import { useEffect, useMemo, useRef } from 'react';
import { motion } from 'motion/react';
import { Crown, X } from 'lucide-react';
import type { ElasticsearchState, RunState } from '../contract.ts';
import { allNodes, focusCluster, podVisual, VISUAL_LABEL, type NodeVisual } from '../lib/derive.ts';
import { PREDICATES } from '../lib/explain.ts';
import { PRODUCTION_TOPOLOGY, upgradeOrder, type OrderedNode, type TopoSet } from '../lib/topology.ts';
import { useView } from '../view.ts';
import { Logo } from './Logo.tsx';

interface NodeStatus {
  visual: NodeVisual;
  version: string | null;
  done: boolean;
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

function statusMap(es: ElasticsearchState, run: RunState | null): Map<string, NodeStatus> {
  const m = new Map<string, NodeStatus>();
  for (const n of allNodes(es)) {
    const visual = podVisual(n, run);
    m.set(n.name, { visual, version: n.version, done: n.version === es.specVersion && n.ready && n.lifecycle === 'running', elected: n.isElectedMaster });
  }
  return m;
}

const WHY: { title: string; text: string; source: string }[] = [
  {
    title: 'Dedicated master nodes (3)',
    text: 'Masters hold no data, so restarting one moves no shards. ECK upgrades them last and one at a time; with three master-eligible nodes the cluster keeps a voting majority while one restarts.',
    source: 'ECK upgrade predicates one_master_at_a_time and do_not_delete_last_master…; Elasticsearch docs on resilient clusters',
  },
  {
    title: 'Data nodes, at least one replica',
    text: `ECK restarts a data node only when it is safe: ${PREDICATES.do_not_delete_pods_with_same_shards.toLowerCase()} Tiers go frozen → cold → warm → hot so ILM can keep moving data.`,
    source: 'ECK upgrade predicates',
  },
  {
    title: 'One node at a time',
    text: 'The default change budget allows one unavailable node. Before deleting a Pod ECK asks Elasticsearch for a restart-type node shutdown and waits for it to complete.',
    source: 'ECK nodes orchestration docs; cloud-on-k8s driver/stateful upgrade.go',
  },
  {
    title: 'Kibana (2 or more Pods)',
    text: 'More Pods help for configuration changes, which roll. A version change uses the Recreate strategy, so Kibana is briefly down regardless of the Pod count, and it only starts after Elasticsearch is upgraded.',
    source: 'cloud-on-k8s kibana/driver.go getStrategyType; ECK upgrade docs',
  },
  {
    title: 'Operator',
    text: 'The operator is not in the data path. It decides the order and pace of the roll; Helm or Argo CD only change the spec.',
    source: 'ECK docs',
  },
  {
    title: 'Snapshot first',
    text: 'Elasticsearch nodes cannot be downgraded, so a snapshot taken before the upgrade is the way back.',
    source: 'ECK nodes orchestration docs',
  },
];

export function ProductionFlyout({ onClose }: { onClose: () => void }) {
  const view = useView();
  const closeRef = useRef<HTMLButtonElement>(null);
  const es = focusCluster(view.state, view.run);
  const fromLive = view.mode === 'live' && view.flow === 'helm' && !!es && es.nodeSets.length > 0;
  const topo = useMemo(() => (fromLive && es ? liveTopology(es) : PRODUCTION_TOPOLOGY), [fromLive, es]);
  const order = useMemo(() => upgradeOrder(topo), [topo]);
  const status = fromLive && es ? statusMap(es, view.run) : null;
  const kbPods = fromLive ? (view.state.kibana?.pods.length ?? 0) : 2;

  useEffect(() => {
    closeRef.current?.focus();
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onClose]);

  const bySet = new Map<string, OrderedNode[]>();
  for (const o of order) bySet.set(o.set, [...(bySet.get(o.set) ?? []), o]);
  const firstPending = status ? order.find((o) => !status.get(o.name)?.done) : undefined;

  return (
    <div className="flyout-backdrop" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <motion.aside
        className="flyout"
        role="dialog"
        aria-modal="true"
        aria-labelledby="flyout-title"
        initial={{ x: 40, opacity: 0 }}
        animate={{ x: 0, opacity: 1 }}
        transition={{ duration: 0.25, ease: 'easeOut' }}
      >
        <header className="flyout-head">
          <div>
            <h2 id="flyout-title">Production layout</h2>
            <p>
              {fromLive && es
                ? `Your live Helm cluster ${es.name}, in the order ECK will restart it.`
                : 'An illustrative production-style layout, in the order ECK restarts it.'}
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
          <div className="prod-diagram">
            <div className="prod-col">
              <div className="prod-box prod-op">
                <Logo name="elastic" size={20} />
                <span>
                  <b>ECK operator</b>
                  <small>decides order and pace</small>
                </span>
              </div>
              <div className="prod-box prod-kb">
                <Logo name="kibana" size={20} />
                <span>
                  <b>Kibana × {kbPods || 1}</b>
                  <small>after Elasticsearch · Recreate on version change</small>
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
                          <div className="prod-node" key={o.name} data-done={st?.done || undefined} data-visual={st?.visual} data-next={firstPending?.name === o.name || undefined}>
                            <span className="prod-order">{o.order}</span>
                            <span className="prod-name">{o.name.replace(/^.*-es-/, '')}</span>
                            {st?.elected && <Crown size={12} aria-label="elected master" />}
                            {st && <small>{st.done ? st.version : VISUAL_LABEL[st.visual]}</small>}
                          </div>
                        );
                      })}
                  </div>
                </div>
              ))}
            </div>
          </div>

          <h3>Rolling upgrade order</h3>
          <ol className="prod-order-list">
            {order.map((o) => {
              const st = status?.get(o.name);
              return (
                <li key={o.name} data-done={st?.done || undefined} data-next={firstPending?.name === o.name || undefined}>
                  <span className="prod-order">{o.order}</span>
                  <code>{o.name}</code>
                  <span className="muted">{o.reason}</span>
                  {st && <span className="prod-state">{st.done ? `on ${st.version}` : VISUAL_LABEL[st.visual]}</span>}
                </li>
              );
            })}
            <li>
              <span className="prod-order">{order.length + 1}</span>
              <code>Kibana</code>
              <span className="muted">After Elasticsearch is upgraded; all Kibana Pods are replaced together</span>
            </li>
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
