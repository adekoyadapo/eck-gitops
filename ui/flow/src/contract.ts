// Types from docs/flow/CONTRACT.md. Keep names and shapes identical to the
// contract; the bridge and the make workflows code against the same document.
// Fields marked "§7" are the bridge's optional additions (CONTRACT.md §7).

export type FlowName = 'gitops' | 'helm' | 'kubectl';

export type Actor =
  | 'engineer'
  | 'make'
  | 'git'
  | 'gitea'
  | 'argocd'
  | 'helm'
  | 'kubernetes'
  | 'eck-operator'
  | 'elasticsearch'
  | 'kibana'
  | 'minio'
  | 'ingress'
  | 'app';

export interface PlanStep {
  id: string;
  title: string;
  actor: Actor;
  target?: string;
  explain?: string;
  /** Helm path plans: "failed" marks a step the scenario expects to fail. */
  expect?: string;
}

export type EventType = 'run.start' | 'step.start' | 'step.end' | 'note' | 'run.end';
export type EventStatus = 'running' | 'ok' | 'failed' | 'skipped' | 'rolled-back';

export interface FlowEvent {
  v: 1;
  seq?: number;
  ts: string;
  flow: FlowName | 'unknown';
  run_id: string;
  type: EventType;
  step?: string;
  title?: string;
  status?: EventStatus;
  actor?: Actor;
  target?: string;
  detail?: string;
  command?: string;
  data?: Record<string, unknown>;
}

export interface K8sNode {
  name: string;
  role: 'server' | 'agent';
  ready: boolean;
}

export type PodPhase = 'Pending' | 'Running' | 'Succeeded' | 'Failed' | 'Unknown';
export type PodLifecycle =
  | 'running'
  | 'terminating'
  | 'pending'
  | 'pulling'
  | 'starting'
  | 'image-error'
  | 'crashloop'
  | 'failed';

export interface PodState {
  name: string;
  phase: PodPhase;
  ready: boolean;
  lifecycle: PodLifecycle;
  image: string;
  version: string | null;
  restarts: number;
  k8sNode: string | null;
  startedAt: string | null;
  reason?: string;
}

export interface EsNode extends PodState {
  roles: string[];
  joined: boolean;
  esVersion: string | null;
  isElectedMaster: boolean;
  shards?: number;
}

export interface NodeSetState {
  name: string;
  roles: string[];
  desiredCount: number;
  statefulSet: string;
  nodes: EsNode[];
}

export type Health = 'green' | 'yellow' | 'red' | 'unknown';

export interface EsClusterStats {
  numberOfNodes: number;
  activeShards: number;
  relocatingShards: number;
  initializingShards: number;
  unassignedShards: number;
  activeShardsPercent: number;
  shardAllocation?: string;
}

export interface UpgradeInProgressNode {
  name: string;
  status?: string;
  message?: string;
  predicate?: string;
}

export interface Condition {
  type: string;
  status: string;
  message?: string;
  lastTransitionTime?: string;
}

export interface ElasticsearchState {
  name: string;
  namespace: string;
  specVersion: string;
  statusVersion: string | null;
  phase: string | null;
  health: Health;
  availableNodes: number;
  conditions: Condition[];
  upgradeInProgress: UpgradeInProgressNode[];
  nodeSets: NodeSetState[];
  cluster?: EsClusterStats;
  docs?: number;
  /** §7 */
  generation?: number;
  /** §7 */
  observedGeneration?: number;
}

export interface KibanaState {
  name: string;
  namespace: string;
  specVersion: string;
  statusVersion: string | null;
  health: Health;
  pods: PodState[];
}

export interface OperatorState {
  namespace: string;
  version: string | null;
  ready: boolean;
  pod: PodState | null;
  installedBy: 'helm' | 'manifest' | null;
}

export interface IngressState {
  controllerReady: boolean;
  className: string | null;
  hosts: { host: string; service: string; url: string }[];
}

export interface AppState {
  name: string;
  namespace: string;
  desiredReplicas: number;
  readyReplicas: number;
  trafficMode: 'peak' | 'offpeak' | 'pause' | null;
  stats?: Record<string, unknown>;
}

export interface SnapshotInfo {
  name: string;
  state: string;
  startTime: string;
  endTime: string | null;
  indices: number;
}

export interface SnapshotState {
  repository: string | null;
  count: number;
  latest: SnapshotInfo | null;
}

export interface HelmRelease {
  name: string;
  namespace: string;
  chart: string;
  appVersion: string;
  revision: number;
  status: string;
  updated: string;
}

export interface HelmHistoryEntry {
  release: string;
  revision: number;
  status: string;
  chart: string;
  description: string;
  updated: string;
}

export interface HelmState {
  releases: HelmRelease[];
  history: HelmHistoryEntry[];
}

export interface ArgoResource {
  kind: string;
  name: string;
  status: string;
  health: string | null;
  syncWave: string | null;
  hookPhase: string | null;
}

export interface ArgoState {
  app: string;
  syncStatus: string;
  healthStatus: string;
  targetRevision: string;
  revision: string | null;
  operationPhase: string | null;
  operationMessage: string | null;
  resources: ArgoResource[];
}

export interface GitState {
  targetRevision: string;
  scratchBranches: string[];
}

export interface K8sEvent {
  ts: string;
  type: 'Normal' | 'Warning';
  reason: string;
  object: string;
  message: string;
  source: string;
}

export type StepStatus = 'pending' | 'running' | 'ok' | 'failed' | 'skipped' | 'rolled-back';
export type RunStatus = 'running' | 'ok' | 'failed' | 'rolled-back';

export interface StepNote {
  ts: string;
  detail: string;
  actor?: Actor;
  target?: string;
}

export interface StepState {
  id: string;
  title: string;
  actor: Actor | null;
  target?: string;
  explain?: string;
  command?: string;
  status: StepStatus;
  startedAt: string | null;
  endedAt: string | null;
  detail?: string;
  notes: StepNote[];
  expect?: string;
}

export interface RunState {
  id: string;
  flow: FlowName | 'unknown';
  kind: string;
  scenario?: string;
  title: string;
  from?: string;
  to?: string;
  status: RunStatus;
  startedAt: string;
  endedAt: string | null;
  currentStep: string | null;
  steps: StepState[];
  /** §7 */
  command?: string;
  /** §7: notes that name no step. */
  notes?: StepNote[];
}

export interface FlowState {
  v: 1;
  generatedAt: string;
  mode: 'live' | 'idle';
  flow: FlowName | null;
  detected: Record<FlowName, boolean>;
  cluster: { name: string; context: string; nodes: K8sNode[] } | null;
  operator: OperatorState | null;
  elasticsearch: ElasticsearchState[];
  kibana: KibanaState | null;
  ingress: IngressState | null;
  app: AppState | null;
  snapshots: SnapshotState | null;
  helm: HelmState | null;
  argocd: ArgoState | null;
  git: GitState | null;
  events: K8sEvent[];
  run: RunState | null;
  errors: string[];
}

export interface ReplayMeta {
  id: string;
  title: string;
  flow: FlowName;
  kind: string;
  scenario?: string;
  from?: string;
  to?: string;
  source: 'recorded' | 'illustrative';
  recordedAt: string;
  durationMs: number;
  outcome: 'ok' | 'failed' | 'rolled-back';
  /** Run id in the Helm path's events.jsonl that the step events come from. */
  basedOn?: string;
  /** Caveat shown with the replay. */
  note?: string;
}

export interface ReplayFrame {
  t: number;
  state: FlowState;
}

export type ReplayEvent = FlowEvent & { t: number };

export interface Replay {
  v: 1;
  meta: ReplayMeta;
  frames: ReplayFrame[];
  events: ReplayEvent[];
}
