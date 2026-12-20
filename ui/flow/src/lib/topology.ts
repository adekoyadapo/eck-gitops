// Order in which the ECK operator restarts Elasticsearch nodes during a version
// upgrade, from cloud-on-k8s pkg/controller/elasticsearch/driver/stateful:
//  - sortCandidates: master-ineligible Pods before master-eligible Pods, then
//    StatefulSet name ascending, then highest ordinal first;
//  - data_tier_with_higher_priority_must_be_upgraded_first: frozen, cold, warm,
//    then hot;
//  - one_master_at_a_time, and the default maxUnavailable of 1, so one Pod at a
//    time in practice.
// Kibana follows once Elasticsearch is upgraded, all Pods together (the
// operator switches the Kibana Deployment to the Recreate strategy for a
// version change).

export interface TopoSet {
  name: string;
  roles: string[];
  count: number;
  statefulSet?: string;
}

export interface OrderedNode {
  name: string;
  set: string;
  ordinal: number;
  order: number;
  isMaster: boolean;
  tier: string | null;
  reason: string;
}

const TIER_PRIORITY: Record<string, number> = { data_frozen: 0, data_cold: 1, data_warm: 2, data_hot: 3 };

export function isMasterEligible(roles: readonly string[]): boolean {
  return roles.length === 0 || roles.includes('master');
}

export function tierOf(roles: readonly string[]): string | null {
  let best: string | null = null;
  for (const r of roles) if (r in TIER_PRIORITY && (best === null || TIER_PRIORITY[r] > TIER_PRIORITY[best])) best = r;
  return best;
}

export function upgradeOrder(sets: readonly TopoSet[]): OrderedNode[] {
  const nodes: Omit<OrderedNode, 'order' | 'reason'>[] = [];
  for (const s of sets) {
    const sset = s.statefulSet ?? s.name;
    for (let i = 0; i < s.count; i++) {
      nodes.push({ name: `${sset}-${i}`, set: s.name, ordinal: i, isMaster: isMasterEligible(s.roles), tier: tierOf(s.roles) });
    }
  }
  const tierRank = (t: string | null) => (t === null ? 4 : TIER_PRIORITY[t]);
  nodes.sort((a, b) => {
    if (a.isMaster !== b.isMaster) return a.isMaster ? 1 : -1;
    if (!a.isMaster) {
      const d = tierRank(a.tier) - tierRank(b.tier);
      if (d !== 0) return d;
    }
    if (a.set !== b.set) return a.set < b.set ? -1 : 1;
    return b.ordinal - a.ordinal;
  });
  return nodes.map((n, i) => ({
    ...n,
    order: i + 1,
    reason: n.isMaster
      ? 'Master-eligible: restarted after every master-ineligible node, one master at a time'
      : n.tier
        ? `Data tier ${n.tier.replace('data_', '')}: tiers go frozen → cold → warm → hot`
        : 'Master-ineligible: restarted before any master-eligible node',
  }));
}

/** Illustrative production-style topology for the flyout when no live Helm cluster is available. */
export const PRODUCTION_TOPOLOGY: TopoSet[] = [
  { name: 'master', roles: ['master'], count: 3, statefulSet: 'prod-es-master' },
  { name: 'hot', roles: ['data_hot', 'data_content', 'ingest'], count: 3, statefulSet: 'prod-es-hot' },
  { name: 'warm', roles: ['data_warm'], count: 2, statefulSet: 'prod-es-warm' },
];
