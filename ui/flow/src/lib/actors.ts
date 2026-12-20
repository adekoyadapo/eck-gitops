import type { Actor, FlowName } from '../contract.ts';

export interface ActorInfo {
  label: string;
  /** Position on the request path, left to right. Unknown actors go last. */
  rank: number;
  role: string;
}

const ACTORS: Record<string, ActorInfo> = {
  engineer: { label: 'Engineer', rank: 0, role: 'Starts the run from a terminal' },
  make: { label: 'make', rank: 1, role: 'Runs the scripted workflow and its gates' },
  git: { label: 'Git', rank: 2, role: 'Holds the desired state as a commit' },
  gitea: { label: 'Gitea', rank: 3, role: 'In-cluster Git server Argo CD reads from' },
  argocd: { label: 'Argo CD', rank: 4, role: 'Applies the Git revision to the cluster in sync waves' },
  helm: { label: 'Helm', rank: 5, role: 'Renders the chart and applies the release' },
  kubernetes: { label: 'Kubernetes', rank: 6, role: 'API server and controllers that create and delete Pods' },
  'eck-operator': { label: 'ECK operator', rank: 7, role: 'Reconciles Elasticsearch and Kibana resources' },
  elasticsearch: { label: 'Elasticsearch', rank: 8, role: 'The search and storage cluster' },
  kibana: { label: 'Kibana', rank: 9, role: 'UI on top of Elasticsearch' },
  minio: { label: 'MinIO', rank: 10, role: 'S3-compatible snapshot repository' },
  ingress: { label: 'Ingress', rank: 11, role: 'Routes external hostnames to services' },
  app: { label: 'Search app', rank: 12, role: 'Continuous read/write traffic against Elasticsearch' },
};

export function actorInfo(a: Actor | string | null | undefined): ActorInfo {
  if (!a) return { label: 'Unknown', rank: 99, role: '' };
  return ACTORS[a] ?? { label: a, rank: 50, role: '' };
}

export function actorLabel(a: Actor | string | null | undefined): string {
  return actorInfo(a).label;
}

/** Actors to draw on the request path: the engineer plus everyone in the plan, ordered by rank. */
export function railActors(actors: readonly (Actor | null | undefined)[]): Actor[] {
  const set = new Set<Actor>(['engineer']);
  for (const a of actors) if (a) set.add(a);
  return [...set].sort((x, y) => actorInfo(x).rank - actorInfo(y).rank);
}

export interface FlowInfo {
  label: string;
  short: string;
  path: string;
}

const FLOWS: Record<string, FlowInfo> = {
  gitops: { label: 'GitOps', short: 'GitOps', path: 'Engineer → Git → Argo CD → ECK operator → Pods' },
  helm: { label: 'Helm', short: 'Helm', path: 'Engineer → helm upgrade → ECK operator → Pods' },
  kubectl: { label: 'kubectl', short: 'kubectl', path: 'Engineer → kubectl apply → ECK operator → Pods' },
};

export function flowInfo(f: FlowName | string | null | undefined): FlowInfo {
  if (!f) return { label: 'Unknown flow', short: '?', path: '' };
  return FLOWS[f] ?? { label: f, short: f, path: '' };
}
