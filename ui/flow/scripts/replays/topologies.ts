// Starting states for the two ECK flows in shipped synthetic replays.
// GitOps uses the names in charts/eck-stack/values.yaml; Helm models the
// 3-master + 3-data topology in helm/values/eck-stack.yaml.
import type { FlowState } from '../../src/contract.ts';
import { emptyState } from '../../src/lib/parse.ts';
import { ES_IMAGE, KB_IMAGE, esPod, kbPod } from './sim.ts';

const HOST = '127-0-0-1.sslip.io';

function hosts(names: [string, string, 'http' | 'https'][] | [string, string][]) {
  return names.map(([h, service, scheme]) => {
    const proto = scheme ?? (h === 'search' ? 'http' : 'https');
    return { host: `${h}.${HOST}`, service, url: `${proto}://${h}.${HOST}` };
  });
}

function appStats(mode: 'peak' | 'offpeak' | 'pause', ok: number) {
  return { mode, totals: { ok, failed: 0 }, latency_ms: { p50: 4.5, p95: 9.6, p99: 14.7, samples: 10000 } };
}

export function gitopsInitial(version: string, startedAt: string, snapshotAt: string): FlowState {
  const s = emptyState();
  s.mode = 'live';
  s.flow = 'gitops';
  s.detected = { gitops: true, helm: false, kubectl: false, ece: false };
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
      ['es01', 'es01-es-http', 'https'], ['es02', 'es02-es-http', 'https'], ['kb01', 'kb01-kb-http', 'https'], ['argocd', 'argocd-server', 'https'],
      ['gitea', 'gitea-http', 'https'], ['minio', 'minio-console', 'https'], ['s3', 'minio', 'https'], ['search', 'search-demo', 'http'],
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
 * Synthetic starting state for the Helm path (helm/values/*.yaml):
 * 3 dedicated masters + 3 data/ingest nodes, ECK operator 3.6.0, Kibana,
 * MinIO snapshot repository, search-demo app, and the five Helm releases.
 */
export function helmInitial(o: HelmStart): FlowState {
  const s = emptyState();
  s.mode = 'live';
  s.flow = 'helm';
  s.generatedAt = o.at;
  s.detected = { gitops: false, helm: true, kubectl: false, ece: false };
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
    pod: {
      name: 'elastic-operator-0',
      phase: 'Running',
      ready: true,
      lifecycle: 'running',
      image: 'docker.elastic.co/eck/eck-operator:3.6.0',
      version: '3.6.0',
      restarts: 0,
      k8sNode: 'k3d-eck-helm-agent-2',
      startedAt: o.at,
    },
  };

  const elected = o.elected ?? 'es01-es-master-2';
  const masterNodes = [0, 1, 2].map((i) => {
    const name = `es01-es-master-${i}`;
    const p = esPod(name, o.version, ['master'], ['k3d-eck-helm-agent-2', 'k3d-eck-helm-agent-0', 'k3d-eck-helm-agent-1'][i], o.at, 0);
    delete p.shards;
    p.isElectedMaster = name === elected;
    p.image = `${ES_IMAGE}:${o.version}`;
    return p;
  });
  const dataNodes = [0, 1, 2].map((i) => {
    const p = esPod(`es01-es-data-${i}`, o.version, ['data', 'ingest'], ['k3d-eck-helm-server-0', 'k3d-eck-helm-agent-1', 'k3d-eck-helm-agent-2'][i], o.at, 24);
    p.image = `${ES_IMAGE}:${o.version}`;
    return p;
  });

  s.elasticsearch = [
    {
      name: 'es01',
      namespace: 'elastic-stack',
      specVersion: o.version,
      statusVersion: o.version,
      phase: 'Ready',
      health: 'green',
      availableNodes: 6,
      generation: o.eckStackRevision,
      observedGeneration: o.eckStackRevision,
      conditions: [
        { type: 'ReconciliationComplete', status: 'True', lastTransitionTime: o.at },
        { type: 'RunningDesiredVersion', status: 'True', message: `All nodes are running version ${o.version}`, lastTransitionTime: o.at },
        { type: 'ElasticsearchIsReachable', status: 'True', message: 'Service elastic-stack/es01-es-internal-http has endpoints', lastTransitionTime: o.at },
        {
          type: 'ResourcesAwareManagement',
          status: 'False',
          message: 'Cannot get compute and storage resources from Elasticsearch resource generation 1: cannot compute resources for NodeSet "master": memory request and limit do not have the same value',
          lastTransitionTime: o.at,
        },
      ],
      upgradeInProgress: [],
      nodeSets: [
        { name: 'master', roles: ['master'], desiredCount: 3, statefulSet: 'es01-es-master', nodes: masterNodes },
        { name: 'data', roles: ['data', 'ingest'], desiredCount: 3, statefulSet: 'es01-es-data', nodes: dataNodes },
      ],
      cluster: {
        numberOfNodes: 6,
        activeShards: 72,
        relocatingShards: 0,
        initializingShards: 0,
        unassignedShards: 0,
        activeShardsPercent: 100,
        shardAllocation: 'all',
      },
      docs: 4289,
    },
  ];

  const kbName = o.kibanaPod ?? 'kb01-kb-5884cd6f46-d9gds';
  const kb = kbPod(kbName, o.version, 'k3d-eck-helm-agent-0', o.at);
  kb.image = `${KB_IMAGE}:${o.version}`;
  s.kibana = {
    name: 'kb01',
    namespace: 'elastic-stack',
    specVersion: o.version,
    statusVersion: o.version,
    health: 'green',
    pods: [kb],
  };

  s.ingress = {
    controllerReady: true,
    className: 'nginx',
    hosts: hosts([
      ['es01', 'es01-es-http', 'https'],
      ['kb01', 'kb01-kb-http', 'https'],
      ['minio', 'minio', 'https'],
      ['s3', 'minio', 'https'],
      ['search', 'search-demo', 'http'],
    ]),
  };

  const mode = o.trafficMode ?? 'peak';
  const replicas = o.appReplicas ?? 1;
  s.app = {
    name: 'search-demo',
    namespace: 'search-demo',
    desiredReplicas: replicas,
    readyReplicas: replicas,
    trafficMode: mode,
    stats: appStats(mode, o.appTotal ?? 100_000),
  };

  const snapName = o.snapshot?.name ?? `baseline-${o.version}-synthetic`;
  const snapAt = o.snapshot?.at ?? o.at;
  s.snapshots = {
    repository: 'minio-s3',
    count: 1,
    latest: { name: snapName, state: 'SUCCESS', startTime: snapAt, endTime: snapAt, indices: 16 },
  };

  const otherReleases = [
    { name: 'elastic-operator', namespace: 'elastic-system', chart: 'eck-operator-3.6.0', appVersion: '3.6.0', revision: 3, status: 'deployed', updated: o.at },
    { name: 'ingress-nginx', namespace: 'ingress-nginx', chart: 'ingress-nginx-4.15.1', appVersion: '1.15.1', revision: 3, status: 'deployed', updated: o.at },
    { name: 'minio', namespace: 'minio', chart: 'minio-0.1.0', appVersion: 'RELEASE.2025-10-15T17-29-55Z', revision: 3, status: 'deployed', updated: o.at },
    { name: 'search-demo', namespace: 'search-demo', chart: 'search-demo-0.1.0', appVersion: 'local', revision: 3, status: 'deployed', updated: o.at },
  ];
  const history = [];
  for (let r = 1; r <= o.eckStackRevision; r++) {
    history.push({
      release: 'eck-stack',
      revision: r,
      status: r === o.eckStackRevision ? 'deployed' : 'superseded',
      chart: 'eck-stack-0.21.0',
      description: r === 1 ? 'Install complete' : 'Upgrade complete',
      updated: o.at,
    });
  }
  for (const rel of otherReleases) {
    for (let r = 1; r <= rel.revision; r++) {
      history.push({
        release: rel.name,
        revision: r,
        status: r === rel.revision ? 'deployed' : 'superseded',
        chart: rel.chart,
        description: r === 1 ? 'Install complete' : 'Upgrade complete',
        updated: o.at,
      });
    }
  }
  s.helm = {
    releases: [
      { name: 'eck-stack', namespace: 'elastic-stack', chart: 'eck-stack-0.21.0', appVersion: '', revision: o.eckStackRevision, status: 'deployed', updated: o.at },
      ...otherReleases,
    ],
    history,
  };
  s.argocd = null;
  s.git = null;
  s.events = [];
  return s;
}
