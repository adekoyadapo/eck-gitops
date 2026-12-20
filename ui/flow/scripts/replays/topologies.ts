// Starting states for the two flows. GitOps uses the names in flow-bridge
// charts/eck-stack/values.yaml; Helm starts from a state the bridge captured.
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { FlowState } from '../../src/contract.ts';
import { emptyState, parseFlowState } from '../../src/lib/parse.ts';
import { ES_IMAGE, KB_IMAGE, esPod, kbPod } from './sim.ts';

const HOST = '127-0-0-1.sslip.io';

function hosts(names: [string, string][]) {
  return names.map(([h, service]) => ({ host: `${h}.${HOST}`, service, url: `https://${h}.${HOST}` }));
}

function appStats(mode: 'peak' | 'offpeak' | 'pause', ok: number) {
  return { mode, totals: { ok, failed: 0 }, latency_ms: { p50: 4.5, p95: 9.6, p99: 14.7, samples: 10000 } };
}

export function gitopsInitial(version: string, startedAt: string, snapshotAt: string): FlowState {
  const s = emptyState();
  s.mode = 'live';
  s.flow = 'gitops';
  s.detected = { gitops: true, helm: false, kubectl: false };
  s.cluster = {
    name: 'eck-gitops',
    context: 'k3d-eck-gitops',
    nodes: [
      { name: 'k3d-eck-gitops-server-0', role: 'server', ready: true },
      { name: 'k3d-eck-gitops-agent-0', role: 'agent', ready: true },
      { name: 'k3d-eck-gitops-agent-1', role: 'agent', ready: true },
    ],
  };
  s.operator = {
    namespace: 'elastic-system',
    version: '3.5.0',
    ready: true,
    installedBy: 'manifest',
    pod: { name: 'elastic-operator-0', phase: 'Running', ready: true, lifecycle: 'running', image: 'docker.elastic.co/eck/eck-operator:3.5.0', version: '3.5.0', restarts: 0, k8sNode: 'k3d-eck-gitops-server-0', startedAt },
  };
  const mixed = ['master', 'data', 'ingest'];
  const es01Nodes = [0, 1, 2].map((i) =>
    esPod(`es01-es-default-${i}`, version, mixed, ['k3d-eck-gitops-agent-0', 'k3d-eck-gitops-agent-1', 'k3d-eck-gitops-server-0'][i], startedAt, 8),
  );
  es01Nodes[1].isElectedMaster = true;
  const es02Nodes = [0, 1].map((i) =>
    esPod(`es02-es-default-${i}`, version, mixed, ['k3d-eck-gitops-agent-1', 'k3d-eck-gitops-agent-0'][i], startedAt, 5),
  );
  es02Nodes[0].isElectedMaster = true;
  s.elasticsearch = [
    {
      name: 'es01',
      namespace: 'elastic-stack',
      specVersion: version,
      statusVersion: version,
      phase: 'Ready',
      health: 'green',
      availableNodes: 3,
      conditions: [
        { type: 'ReconciliationComplete', status: 'True', lastTransitionTime: startedAt },
        { type: 'RunningDesiredVersion', status: 'True', lastTransitionTime: startedAt },
        { type: 'ElasticsearchIsReachable', status: 'True', lastTransitionTime: startedAt },
      ],
      upgradeInProgress: [],
      nodeSets: [{ name: 'default', roles: mixed, desiredCount: 3, statefulSet: 'es01-es-default', nodes: es01Nodes }],
      cluster: { numberOfNodes: 3, activeShards: 24, relocatingShards: 0, initializingShards: 0, unassignedShards: 0, activeShardsPercent: 100 },
      docs: 482_310,
    },
    {
      name: 'es02',
      namespace: 'elastic-stack',
      specVersion: version,
      statusVersion: version,
      phase: 'Ready',
      health: 'green',
      availableNodes: 2,
      conditions: [{ type: 'ReconciliationComplete', status: 'True', lastTransitionTime: startedAt }],
      upgradeInProgress: [],
      nodeSets: [{ name: 'default', roles: mixed, desiredCount: 2, statefulSet: 'es02-es-default', nodes: es02Nodes }],
      cluster: { numberOfNodes: 2, activeShards: 10, relocatingShards: 0, initializingShards: 0, unassignedShards: 0, activeShardsPercent: 100 },
      docs: 61_204,
    },
  ];
  s.kibana = {
    name: 'kb01',
    namespace: 'elastic-stack',
    specVersion: version,
    statusVersion: version,
    health: 'green',
    pods: [kbPod('kb01-kb-6c9d7f8b4d-q7xkz', version, 'k3d-eck-gitops-agent-0', startedAt)],
  };
  s.ingress = {
    controllerReady: true,
    className: 'nginx',
    hosts: hosts([
      ['es01', 'es01-es-http'], ['es02', 'es02-es-http'], ['kb01', 'kb01-kb-http'], ['argocd', 'argocd-server'],
      ['gitea', 'gitea-http'], ['minio', 'minio-console'], ['s3', 'minio'], ['search', 'search-demo'],
    ]),
  };
  s.app = { name: 'search-demo', namespace: 'search-demo', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'peak', stats: appStats('peak', 1_204_880) };
  s.snapshots = {
    repository: 'minio-s3',
    count: 4,
    latest: { name: `eck-gitops-manual-${snapshotAt.replace(/[-:]/g, '').replace(/\.\d+/, '')}`, state: 'SUCCESS', startTime: snapshotAt, endTime: snapshotAt, indices: 27 },
  };
  s.argocd = {
    app: 'eck-gitops',
    syncStatus: 'Synced',
    healthStatus: 'Healthy',
    targetRevision: 'main',
    revision: '3f2c9e1',
    operationPhase: 'Succeeded',
    operationMessage: 'successfully synced (all tasks run)',
    resources: [
      { kind: 'ConfigMap', name: 'eck-stack-sync-waves', status: 'Synced', health: null, syncWave: '0', hookPhase: null },
      { kind: 'Elasticsearch', name: 'es01', status: 'Synced', health: 'Healthy', syncWave: '10', hookPhase: null },
      { kind: 'Elasticsearch', name: 'es02', status: 'Synced', health: 'Healthy', syncWave: '15', hookPhase: null },
      { kind: 'Kibana', name: 'kb01', status: 'Synced', health: 'Healthy', syncWave: '20', hookPhase: null },
      { kind: 'Ingress', name: 'eck-stack-ingress', status: 'Synced', health: 'Healthy', syncWave: '20', hookPhase: null },
    ],
  };
  s.git = { targetRevision: 'main', scratchBranches: [] };
  s.events = [];
  return s;
}

const FIXTURE = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'fixtures', 'real', 'live-helm-state.json');

export interface HelmStart {
  version: string;
  /** When the state is taken (the run start). */
  at: string;
  eckStackRevision: number;
  /** Pod that is the elected master at the start. */
  elected?: string;
  snapshot?: { name: string; at: string };
  kibanaPod?: string;
  trafficMode?: 'peak' | 'offpeak';
  appReplicas?: number;
  appTotal?: number;
}

/**
 * The Helm path as the bridge reported it (flow-bridge tools/flow/fixtures/
 * live-helm-state.json): release names, charts and app versions, hostnames,
 * Pod placement, conditions. Versions, revisions and the elected master are
 * set for the run that follows.
 */
export function helmInitial(o: HelmStart): FlowState {
  const s = parseFlowState(JSON.parse(readFileSync(FIXTURE, 'utf8')));
  if (!s) throw new Error(`${FIXTURE} is not a FlowState`);
  s.events = [];
  s.run = null;
  s.errors = [];
  s.generatedAt = o.at;
  const es = s.elasticsearch[0];
  es.specVersion = o.version;
  es.statusVersion = o.version;
  es.generation = o.eckStackRevision;
  es.observedGeneration = o.eckStackRevision;
  es.conditions = es.conditions.map((c) =>
    c.type === 'RunningDesiredVersion' ? { ...c, message: `All nodes are running version ${o.version}` } : c,
  );
  for (const set of es.nodeSets) {
    for (const n of set.nodes) {
      n.image = `${ES_IMAGE}:${o.version}`;
      n.version = o.version;
      n.esVersion = o.version;
      n.isElectedMaster = o.elected ? n.name === o.elected : n.isElectedMaster;
    }
  }
  const kb = s.kibana!;
  kb.specVersion = o.version;
  kb.statusVersion = o.version;
  kb.pods = kb.pods.map((p) => ({ ...p, name: o.kibanaPod ?? p.name, image: `${KB_IMAGE}:${o.version}`, version: o.version }));
  const app = s.app!;
  app.trafficMode = o.trafficMode ?? 'peak';
  app.desiredReplicas = o.appReplicas ?? 1;
  app.readyReplicas = o.appReplicas ?? 1;
  if (app.stats) {
    app.stats = { mode: app.trafficMode, totals: { ok: o.appTotal ?? 100_000 }, latency_ms: app.stats.latency_ms };
  }
  if (o.snapshot && s.snapshots) {
    s.snapshots.latest = { name: o.snapshot.name, state: 'SUCCESS', startTime: o.snapshot.at, endTime: o.snapshot.at, indices: s.snapshots.latest?.indices ?? 16 };
  }
  const h = s.helm!;
  const stack = h.releases.find((r) => r.name === 'eck-stack')!;
  stack.revision = o.eckStackRevision;
  h.history = h.history.filter((x) => x.release !== 'eck-stack');
  for (let r = 1; r <= o.eckStackRevision; r++) {
    h.history.push({
      release: 'eck-stack',
      revision: r,
      status: r === o.eckStackRevision ? 'deployed' : 'superseded',
      chart: stack.chart,
      description: r === 1 ? 'Install complete' : 'Upgrade complete',
      updated: o.at,
    });
  }
  return s;
}
