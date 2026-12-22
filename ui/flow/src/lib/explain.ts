// Words the UI uses about operator and cluster behaviour. Every statement here
// is backed by an entry in SOURCES.md (ECK 3.6.0, commit dd1edd88); keep them
// in step. Facts come from FlowState; anything about how ECK usually behaves is
// worded as an expectation.
import type { ElasticsearchState, EsNode, FlowState, K8sEvent, KibanaState, RunState, StepState, UpgradeInProgressNode } from '../contract.ts';
import { allNodes, focusCluster, ms } from './derive.ts';

/**
 * ECK upgrade predicates, worded after docs/reference/upgrade-predicates.md;
 * names as in pkg/controller/elasticsearch/driver/stateful/upgrade_predicates.go.
 */
export const PREDICATES: Record<string, string> = {
  data_tier_with_higher_priority_must_be_upgraded_first:
    'Upgrade the frozen tier first, then cold, then warm, and hot last, so ILM can keep moving data through the tiers.',
  do_not_restart_healthy_node_if_MaxUnavailable_reached: 'If maxUnavailable is reached, only unhealthy Pods may be deleted.',
  skip_already_terminating_pods: 'Do not restart Pods that are already terminating.',
  only_restart_healthy_node_if_green_or_yellow: 'Only restart healthy nodes if cluster health is green or yellow, never red.',
  if_yellow_only_restart_upgrading_nodes_with_unassigned_replicas:
    'Replicas of primaries on an upgraded node cannot be assigned to a node on the old version, so some restarts are allowed while yellow.',
  require_started_replica: 'While yellow, a node may be deleted only if it does not hold the only copy of a shard.',
  one_master_at_a_time: 'Only one master-eligible node is upgraded at a time.',
  do_not_delete_last_master_if_all_master_ineligible_nodes_are_not_upgraded:
    'All master-ineligible nodes are upgraded before the last master-eligible node.',
  do_not_delete_pods_with_same_shards: 'Two Pods holding the same shard are never deleted at the same time.',
  do_not_delete_all_members_of_a_tier: 'Never delete every node that shares the same roles at once.',
};

/** What a step does, in the words of the plan that declared it. No guessing from the title. */
export function stepExplain(step: Pick<StepState, 'explain'>): string | null {
  return step.explain ?? null;
}

export const COMPONENT_EXPLAIN = {
  operator:
    'Watches Elasticsearch and Kibana resources and changes Pods to match their spec. It decides the order of a rolling upgrade; Helm, kubectl or Argo CD only change the spec.',
  esNode:
    'An Elasticsearch node in a StatefulSet Pod. For a version change ECK usually asks Elasticsearch to prepare the node for a restart, deletes the Pod, and the StatefulSet recreates it from the updated template.',
  esCluster:
    'An Elasticsearch resource managed by ECK. spec.version is what was asked for; the reported version is the lowest version the running nodes report.',
  kibana:
    'A Kibana resource managed by ECK. When its Pods run an older version, ECK replaces them with the Recreate strategy (a short outage); other changes roll with RollingUpdate. ECK holds a version change only while Elasticsearch reports an older major or minor version; a patch difference does not hold it.',
  app: 'A demo app that keeps reading and writing to Elasticsearch, so the effect of the change on clients can be measured.',
  smallCluster:
    'Fewer than three nodes: for a version upgrade ECK does not roll this cluster one node at a time but restarts all nodes together.',
  ingress: 'ingress-nginx routes the external hostnames to Kibana, Elasticsearch and the app.',
  snapshots:
    'MinIO provides the S3 repository for Elasticsearch snapshots. Once a node has started on a newer version it cannot be downgraded in place, so the snapshot taken before the upgrade is the way back. Writes made after the snapshot are not in it.',
};

/** Factual explanations for the Elastic Cloud Enterprise (ECE) upgrade path (docs/ece/). */
export const ECE_EXPLAIN = {
  planChange:
    'An ECE upgrade is a deployment plan change submitted to PUT /api/v1/deployments/{id} (or the Cloud UI). The ECE control plane validates the plan, snapshots Elasticsearch when configured, rolls Elasticsearch, and then upgrades Kibana to match.',
  growThenShrink:
    'ECE upgrades by growing then shrinking: allocators start new containers on the target version, join them to the cluster and migrate shards before removing the old containers, so capacity temporarily increases during the plan.',
  failedPlan:
    'When a plan step fails, ECE records the error in plan_attempt_log and stops the pending plan without rolling back automatically. The existing containers remain live on the previous version until the pending plan is cancelled or replaced.',
  zones:
    'Availability zones group allocator hosts (1 to 3 zones) so Elasticsearch shard copies and Kibana instances stay distributed while containers are added and retired.',
  traffic:
    'Optional workload probes Elasticsearch reads and writes (peak or offpeak) during the plan change and records any window with request failures.',
};

/** Conditions that are False on a healthy cluster (contract §7). */
export const BENIGN_CONDITIONS: Record<string, string> = {
  ResourcesAwareManagement: 'False when the operator cannot compute CPU, memory and storage for every node, so it does not publish Desired Nodes. It says nothing about the upgrade.',
};

export function conditionTone(type: string, status: string): 'ok' | 'neutral' | 'warn' {
  if (status === 'True') return 'ok';
  if (BENIGN_CONDITIONS[type]) return 'neutral';
  return 'warn';
}

// ---------------------------------------------------------------------------
// Versions

function parts(v: string | null | undefined): [number, number, number] | null {
  const m = /^(\d+)\.(\d+)\.(\d+)/.exec(v ?? '');
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}

/** True when `a` is a newer major or minor than `b` (patch ignored). */
export function newerMinor(a: string | null | undefined, b: string | null | undefined): boolean | null {
  const x = parts(a);
  const y = parts(b);
  if (!x || !y) return null;
  return x[0] > y[0] || (x[0] === y[0] && x[1] > y[1]);
}

// ---------------------------------------------------------------------------
// Kibana: what the data shows, and what ECK is expected to do

/** ECK's Warning event when it holds a version change (association/conf.go AllowVersion). */
export function kibanaDelayEvent(state: FlowState, run: RunState | null): K8sEvent | null {
  const kb = state.kibana;
  if (!kb) return null;
  const since = ms(run?.startedAt);
  const name = kb.name.toLowerCase();
  let hit: K8sEvent | null = null;
  for (const e of state.events) {
    if (e.reason !== 'Delayed') continue;
    const obj = e.object.toLowerCase();
    if (obj !== `kibana/${name}` && !obj.endsWith(`/${name}`)) continue;
    const t = ms(e.ts);
    if (since !== null && t !== null && t < since) continue;
    if (!hit || (ms(hit.ts) ?? 0) <= (t ?? 0)) hit = e;
  }
  return hit;
}

function kibanaBehind(kb: KibanaState): boolean {
  if (kb.statusVersion && kb.statusVersion !== kb.specVersion) return true;
  return kb.pods.some((p) => p.version && p.version !== kb.specVersion);
}

/** True only when the data shows Kibana held back for Elasticsearch. */
export function kibanaWaitingOnEs(state: FlowState, run: RunState | null): K8sEvent | null {
  const kb = state.kibana;
  if (!kb || !kibanaBehind(kb)) return null;
  return kibanaDelayEvent(state, run);
}

/** How ECK is expected to treat this Kibana change, from the two versions. Explanation, not observation. */
export function kibanaExpectation(state: FlowState, run: RunState | null): string | null {
  const kb = state.kibana;
  if (!kb || !kibanaBehind(kb)) return null;
  const es = focusCluster(state, run);
  const esVersion = es?.statusVersion ?? null;
  const ahead = newerMinor(kb.specVersion, esVersion);
  if (ahead === null) return null;
  if (ahead) {
    return `Expected: ECK holds Kibana ${kb.specVersion} while ${es?.name ?? 'Elasticsearch'} reports ${esVersion}, an older minor or major version.`;
  }
  return `Expected: ${kb.specVersion} and ${esVersion} differ only in the patch version, which does not hold Kibana, so ECK can replace it while Elasticsearch is still rolling.`;
}

// ---------------------------------------------------------------------------
// The operator's upgrade queue and other waits

export interface QueueEntry extends UpgradeInProgressNode {
  cluster: string;
  pod: EsNode | null;
}

/** Every entry of status.inProgressOperations.upgrade.nodes, as reported. */
export function upgradeQueue(state: FlowState): QueueEntry[] {
  const out: QueueEntry[] = [];
  for (const c of state.elasticsearch) {
    const nodes = allNodes(c);
    for (const u of c.upgradeInProgress) out.push({ ...u, cluster: c.name, pod: nodes.find((n) => n.name === u.name) ?? null });
  }
  return out;
}

export function queueFor(es: ElasticsearchState | undefined, pod: string): UpgradeInProgressNode[] {
  return es ? es.upgradeInProgress.filter((u) => u.name === pod) : [];
}

export interface WaitReason {
  kind: 'queue' | 'pod' | 'shards' | 'kibana';
  text: string;
  detail?: string;
  /** Exact predicate name from the operator, when it reported one. */
  predicate?: string;
  status?: string;
  tone: 'info' | 'warn' | 'bad' | 'neutral';
}

function stuck(n: { lifecycle: string }): boolean {
  return n.lifecycle === 'image-error' || n.lifecycle === 'crashloop' || n.lifecycle === 'failed';
}

/**
 * What the data says is holding things up: each queue entry with its own
 * status, message and predicate, Pods that cannot start, shards not yet
 * allocated, and Kibana held for Elasticsearch (only with ECK's event).
 * Empty means nothing was reported, not that everything matches its spec.
 */
export function waitReasons(state: FlowState, run: RunState | null): WaitReason[] {
  const out: WaitReason[] = [];
  for (const q of upgradeQueue(state)) {
    out.push({
      kind: 'queue',
      text: q.name,
      status: q.status,
      detail: q.message,
      predicate: q.predicate,
      tone: q.pod && stuck(q.pod) ? 'bad' : q.predicate ? 'neutral' : 'info',
    });
  }
  for (const c of state.elasticsearch) {
    for (const n of allNodes(c)) {
      if (stuck(n)) out.push({ kind: 'pod', text: `${n.name} cannot start`, detail: n.reason, tone: 'bad' });
    }
    const s = c.cluster;
    if (s && (s.unassignedShards || s.initializingShards || s.relocatingShards)) {
      const bits = [
        s.unassignedShards ? `${s.unassignedShards} unassigned` : '',
        s.initializingShards ? `${s.initializingShards} initializing` : '',
        s.relocatingShards ? `${s.relocatingShards} relocating` : '',
      ].filter(Boolean);
      out.push({ kind: 'shards', text: `${c.name}: ${bits.join(', ')} shards`, detail: `health ${c.health}`, tone: c.health === 'red' ? 'bad' : 'warn' });
    }
  }
  const kb = state.kibana;
  if (kb) {
    const held = kibanaWaitingOnEs(state, run);
    if (held) out.push({ kind: 'kibana', text: `Kibana ${kb.name} waits on Elasticsearch`, detail: held.message, tone: 'neutral' });
    for (const p of kb.pods) {
      if (stuck(p)) out.push({ kind: 'pod', text: `Kibana Pod ${p.name} cannot start`, detail: p.reason, tone: 'bad' });
    }
  }
  return out;
}

export const NO_WAIT_TEXT = 'No wait reported';
