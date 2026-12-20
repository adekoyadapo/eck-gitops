// Starting states for the two flows, using the names in docs/flow/CONTRACT.md
// and charts/eck-stack/values.yaml.
import type { FlowState } from '../../src/contract.ts';
import { emptyState } from '../../src/lib/parse.ts';
import { esPod, kbPod } from './sim.ts';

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
      ['es01', 'es01-es-http'], ['kb01', 'kb01-kb-http'], ['argocd', 'argocd-server'],
      ['gitea', 'gitea-http'], ['minio', 'minio-console'], ['s3', 'minio'], ['search', 'search-demo'],
    ]),
  };
  s.app = { name: 'search-demo', namespace: 'search-demo', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'peak', stats: appStats('peak', 1_204_880) };
  s.snapshots = {
    repository: 'minio-s3',
    count: 4,
    latest: { name: 'gate0-baseline', state: 'SUCCESS', startTime: snapshotAt, endTime: snapshotAt, indices: 27 },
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
      { kind: 'Ingress', name: 'eck-stack', status: 'Synced', health: 'Healthy', syncWave: '20', hookPhase: null },
    ],
  };
  s.git = { targetRevision: 'main', scratchBranches: [] };
  s.events = [];
  return s;
}

export const HELM_RELEASE_BASE = [
  { name: 'ingress-nginx', namespace: 'ingress-nginx', chart: 'ingress-nginx-4.13.3', appVersion: '1.13.3', revision: 1, status: 'deployed' },
  { name: 'elastic-operator', namespace: 'elastic-system', chart: 'eck-operator-3.6.0', appVersion: '3.6.0', revision: 1, status: 'deployed' },
  { name: 'eck-stack', namespace: 'elastic-stack', chart: 'eck-stack-0.21.0', appVersion: '', revision: 1, status: 'deployed' },
  { name: 'minio', namespace: 'minio', chart: 'minio-5.4.0', appVersion: '', revision: 1, status: 'deployed' },
  { name: 'search-demo', namespace: 'search-demo', chart: 'search-demo-0.1.0', appVersion: '', revision: 1, status: 'deployed' },
];

export function helmInitial(version: string, startedAt: string, snapshotAt: string, eckStackRevision = 1): FlowState {
  const s = emptyState();
  s.mode = 'live';
  s.flow = 'helm';
  s.detected = { gitops: false, helm: true, kubectl: false };
  s.cluster = {
    name: 'eck-helm',
    context: 'k3d-eck-helm',
    nodes: [
      { name: 'k3d-eck-helm-server-0', role: 'server', ready: true },
      { name: 'k3d-eck-helm-agent-0', role: 'agent', ready: true },
      { name: 'k3d-eck-helm-agent-1', role: 'agent', ready: true },
      { name: 'k3d-eck-helm-agent-2', role: 'agent', ready: true },
    ],
  };
  s.operator = {
    namespace: 'elastic-system',
    version: '3.6.0',
    ready: true,
    installedBy: 'helm',
    pod: { name: 'elastic-operator-0', phase: 'Running', ready: true, lifecycle: 'running', image: 'docker.elastic.co/eck/eck-operator:3.6.0', version: '3.6.0', restarts: 0, k8sNode: 'k3d-eck-helm-server-0', startedAt },
  };
  const agents = ['k3d-eck-helm-agent-0', 'k3d-eck-helm-agent-1', 'k3d-eck-helm-agent-2'];
  const masters = [0, 1, 2].map((i) => esPod(`es01-es-master-${i}`, version, ['master'], agents[i], startedAt, 0));
  masters[0].isElectedMaster = true;
  const data = [0, 1, 2].map((i) => esPod(`es01-es-data-${i}`, version, ['data', 'ingest'], agents[(i + 1) % 3], startedAt, 8));
  s.elasticsearch = [
    {
      name: 'es01',
      namespace: 'elastic-stack',
      specVersion: version,
      statusVersion: version,
      phase: 'Ready',
      health: 'green',
      availableNodes: 6,
      conditions: [
        { type: 'ReconciliationComplete', status: 'True', lastTransitionTime: startedAt },
        { type: 'RunningDesiredVersion', status: 'True', lastTransitionTime: startedAt },
        { type: 'ElasticsearchIsReachable', status: 'True', lastTransitionTime: startedAt },
      ],
      upgradeInProgress: [],
      nodeSets: [
        { name: 'master', roles: ['master'], desiredCount: 3, statefulSet: 'es01-es-master', nodes: masters },
        { name: 'data', roles: ['data', 'ingest'], desiredCount: 3, statefulSet: 'es01-es-data', nodes: data },
      ],
      cluster: { numberOfNodes: 6, activeShards: 24, relocatingShards: 0, initializingShards: 0, unassignedShards: 0, activeShardsPercent: 100 },
      docs: 482_310,
    },
  ];
  s.kibana = {
    name: 'kb01',
    namespace: 'elastic-stack',
    specVersion: version,
    statusVersion: version,
    health: 'green',
    pods: [kbPod('kb01-kb-7f6d9c8b5c-m4p2r', version, 'k3d-eck-helm-agent-1', startedAt)],
  };
  s.ingress = {
    controllerReady: true,
    className: 'nginx',
    hosts: hosts([['es01', 'es01-es-http'], ['kb01', 'kb01-kb-http'], ['minio', 'minio-console'], ['s3', 'minio'], ['search', 'search-demo']]),
  };
  s.app = { name: 'search-demo', namespace: 'search-demo', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'peak', stats: appStats('peak', 980_112) };
  s.snapshots = {
    repository: 'minio-s3',
    count: 2,
    latest: { name: 'baseline', state: 'SUCCESS', startTime: snapshotAt, endTime: snapshotAt, indices: 27 },
  };
  s.helm = {
    releases: HELM_RELEASE_BASE.map((r) => ({ ...r, revision: r.name === 'eck-stack' ? eckStackRevision : r.revision, updated: startedAt })),
    history: Array.from({ length: eckStackRevision }, (_, i) => ({
      release: 'eck-stack',
      revision: i + 1,
      status: i + 1 === eckStackRevision ? 'deployed' : 'superseded',
      chart: 'eck-stack-0.21.0',
      description: i === 0 ? 'Install complete' : 'Upgrade complete',
      updated: startedAt,
    })),
  };
  s.events = [];
  return s;
}
