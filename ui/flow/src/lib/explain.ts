// Words the UI uses about operator and cluster behaviour. Every statement here
// is backed by an entry in SOURCES.md; keep them in step.
import type { FlowState, KibanaState, RunState, StepState } from '../contract.ts';
import { allNodes, focusCluster } from './derive.ts';

/** ECK upgrade predicates, worded as in docs/reference/upgrade-predicates.md (ECK 2f8ab6aa). */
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

/** Fallback explanations for steps whose plan entry has no `explain` (unplanned recovery steps, mostly). */
const STEP_EXPLAIN: [RegExp, string][] = [
  [/^helm-rollback|rollback/i, 'helm rollback re-applies the manifests of an earlier release revision. For Elasticsearch that is only safe while no node has started on the new version, because downgrading a node is not supported.'],
  [/uninstall/i, 'Removes the release and its Elasticsearch and Kibana resources so the cluster can be rebuilt on the previous version. Data on removed volumes is not kept; the snapshot is the copy that matters.'],
  [/reinstall|install-previous/i, 'Installs the release again on the previous version. The cluster starts empty and is then restored from the pre-upgrade snapshot.'],
  [/restore/i, 'Restores the indices from the pre-upgrade snapshot in the MinIO repository.'],
  [/recover/i, 'With the previous image back in the StatefulSet template, the stuck Pod is recreated and rejoins on the old version.'],
  [/snapshot/i, 'Writes a snapshot to the MinIO repository. Elasticsearch cannot be downgraded in place, so a snapshot is the way back.'],
  [/preflight/i, 'Checks health, the version path and image availability before anything changes.'],
  [/verify|gate/i, 'Checks versions, health, document counts and app errors after the change.'],
  [/reconcile/i, 'The operator sees the changed spec and updates the StatefulSet or Deployment templates. Elasticsearch StatefulSets use the OnDelete strategy, so Pods only change when the operator deletes them.'],
  [/roll.*elasticsearch|roll-es/i, 'The operator restarts one node at a time: node shutdown request, Pod deletion, recreation on the new image, rejoin. Master-ineligible nodes go before master-eligible ones.'],
  [/kibana/i, 'For a version change ECK recreates Kibana (old Pod stops before the new one starts). It starts only after Elasticsearch has been upgraded.'],
  [/sync/i, 'Argo CD applies the Git revision in sync waves, lowest wave first, waiting for each wave to be healthy.'],
  [/traffic|app/i, 'Changes how the search app drives load during the upgrade.'],
];

export function explainStep(step: Pick<StepState, 'id' | 'title' | 'explain'>): string | null {
  if (step.explain) return step.explain;
  for (const [re, text] of STEP_EXPLAIN) if (re.test(step.id) || re.test(step.title)) return text;
  return null;
}

export const COMPONENT_EXPLAIN = {
  operator:
    'Watches Elasticsearch and Kibana resources and changes Pods to match their spec. It owns the order of a rolling upgrade; Helm or Argo CD only change the spec.',
  esNode:
    'An Elasticsearch node in a StatefulSet Pod. During an upgrade ECK asks Elasticsearch to prepare the node for a restart, deletes the Pod, and the StatefulSet recreates it from the updated template.',
  esCluster:
    'An Elasticsearch resource managed by ECK. spec.version is what was asked for; the reported version only moves once the nodes run it.',
  kibana:
    'A Kibana resource managed by ECK. A version change uses the Recreate strategy (brief downtime); other changes roll with RollingUpdate.',
  app: 'A demo app that keeps reading and writing to Elasticsearch so you can see the effect of the upgrade on traffic.',
  smallCluster:
    'Fewer than three nodes: for a version upgrade ECK does not roll this cluster one node at a time but restarts all nodes at once, because two nodes cannot keep a quorum while one restarts.',
  ingress: 'ingress-nginx routes the external hostnames to Kibana, Elasticsearch and the app.',
  snapshots: 'MinIO provides the S3 repository for Elasticsearch snapshots. A snapshot taken before the upgrade is the way back, because nodes cannot be downgraded in place.',
};

export interface WaitReason {
  text: string;
  detail?: string;
  tone: 'info' | 'warn' | 'bad' | 'neutral';
}

function kibanaWaiting(kb: KibanaState | null, esUpgraded: boolean): WaitReason | null {
  if (!kb) return null;
  if (kb.statusVersion && kb.specVersion && kb.statusVersion !== kb.specVersion && !esUpgraded) {
    return { text: `Kibana ${kb.name} waits for Elasticsearch to finish upgrading before it moves to ${kb.specVersion}`, tone: 'neutral' };
  }
  const bad = kb.pods.find((p) => p.lifecycle === 'crashloop' || p.lifecycle === 'image-error');
  if (bad) return { text: `Kibana Pod ${bad.name} is not becoming ready`, detail: bad.reason, tone: 'bad' };
  const moving = kb.pods.find((p) => p.lifecycle !== 'running' || !p.ready);
  if (moving) return { text: `Waiting for Kibana Pod ${moving.name} to become ready`, tone: 'info' };
  return null;
}

/** What the operator is waiting on, from status.inProgressOperations and Pod states. */
export function operatorWaitingOn(state: FlowState, run: RunState | null): WaitReason[] {
  const out: WaitReason[] = [];
  const es = focusCluster(state, run);
  let esUpgraded = true;
  for (const c of state.elasticsearch) {
    const nodes = allNodes(c);
    const behind = nodes.filter((n) => n.version !== c.specVersion);
    if (behind.length || c.statusVersion !== c.specVersion) esUpgraded = false;
    const active = c.upgradeInProgress.find((u) => !u.predicate);
    if (active) {
      const pod = nodes.find((n) => n.name === active.name);
      const reported = active.message ?? active.status;
      if (!pod || pod.lifecycle !== 'running' || !pod.ready || !pod.joined) {
        const what = !pod ? 'to be recreated' : pod.lifecycle === 'terminating' ? 'to shut down' : 'to rejoin the cluster';
        out.push({ text: `${active.name} ${what}`, detail: reported ? `status: ${reported}` : undefined, tone: pod && (pod.lifecycle === 'image-error' || pod.lifecycle === 'crashloop') ? 'bad' : 'info' });
      } else {
        out.push({ text: `${active.name}: ${reported ?? 'in progress'}`, tone: 'info' });
      }
    }
    const held = c.upgradeInProgress.filter((u) => u.predicate);
    if (held.length) {
      const pred = held[0].predicate!;
      out.push({
        text: `${held.length} more node${held.length > 1 ? 's' : ''} queued (${held.map((h) => h.name.replace(`${c.name}-es-`, '')).join(', ')})`,
        detail: `${pred}: ${PREDICATES[pred] ?? 'reported by the operator'}`,
        tone: 'neutral',
      });
    }
    const stuck = nodes.find((n) => n.lifecycle === 'image-error' || n.lifecycle === 'crashloop');
    if (stuck) out.push({ text: `${stuck.name} is not becoming ready, so the roll cannot continue`, detail: stuck.reason, tone: 'bad' });
    else if (!active) {
      const notReady = nodes.find((n) => n.lifecycle !== 'running' || !n.ready || !n.joined);
      if (notReady) out.push({ text: `Waiting for ${notReady.name} to rejoin`, tone: 'info' });
    }
    if (c === es && c.health === 'yellow' && behind.length === 0 && c.phase === 'ApplyingChanges') {
      out.push({ text: `${c.name} is yellow: replica shards still recovering`, tone: 'warn' });
    }
  }
  const kb = kibanaWaiting(state.kibana, esUpgraded);
  if (kb) out.push(kb);
  return out;
}
