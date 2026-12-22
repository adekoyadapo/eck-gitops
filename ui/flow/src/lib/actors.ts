import type { Actor, FlowName, FlowState, RunState } from '../contract.ts';

export interface ActorInfo {
  label: string;
  /** Position on the request path, left to right. Unknown actors go last. */
  rank: number;
  role: string;
}

const ACTORS: Record<string, ActorInfo> = {
  engineer: { label: 'Engineer', rank: 0, role: 'Starts the run from a terminal, API call or UI' },
  make: { label: 'make', rank: 1, role: 'Runs the scripted workflow and its gates' },
  'ece-api': { label: 'ECE API', rank: 2, role: 'Control plane API / UI: validates deployment plans and runs plan steps' },
  ece: { label: 'ECE API', rank: 2, role: 'Control plane API / UI: validates deployment plans and runs plan steps' },
  git: { label: 'Git', rank: 2, role: 'Holds the desired state as a commit' },
  gitea: { label: 'Gitea', rank: 3, role: 'In-cluster Git server Argo CD reads from' },
  argocd: { label: 'Argo CD', rank: 4, role: 'Applies the Git revision to the cluster in sync waves' },
  helm: { label: 'Helm', rank: 5, role: 'Renders the chart and applies the release' },
  kubectl: { label: 'kubectl', rank: 5, role: 'Sends the manifest files to the Kubernetes API' },
  'ece-allocator': { label: 'Allocators / zones', rank: 6, role: 'Allocator hosts across availability zones that schedule containers' },
  allocators: { label: 'Allocators / zones', rank: 6, role: 'Allocator hosts across availability zones that schedule containers' },
  allocator: { label: 'Allocators / zones', rank: 6, role: 'Allocator hosts across availability zones that schedule containers' },
  zones: { label: 'Allocators / zones', rank: 6, role: 'Allocator hosts across availability zones that schedule containers' },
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

export function isEceFlow(flow?: string | null, state?: FlowState | null, run?: RunState | null): boolean {
  return flow === 'ece' || run?.flow === 'ece' || state?.flow === 'ece';
}

/**
 * Normalizes an actor on the ECE path: local `make` triggers talk to the ECE
 * API, so the ECE diagram never shows `make` and maps it onto `ece-api`.
 */
export function normalizeEceActor(a: Actor | string | null | undefined): Actor | null {
  if (!a) return null;
  if (a === 'make' || a === 'ece' || a === 'ece-api' || a === 'api' || a === 'ece-ui' || a === 'api-ui') return 'ece-api';
  if (a === 'allocator' || a === 'allocators' || a === 'ece-allocator' || a === 'zones' || a === 'zone') return 'ece-allocator';
  return a as Actor;
}

const ECK_ONLY_ACTORS = new Set<string>(['make', 'kubernetes', 'eck-operator', 'helm', 'kubectl', 'git', 'gitea', 'argocd']);

/** Actors to draw on the request path: the engineer plus everyone in the plan, ordered by rank. */
export function railActors(actors: readonly (Actor | null | undefined)[], flow?: string | null): Actor[] {
  if (flow === 'ece') {
    const set = new Set<Actor>(['engineer', 'ece-api', 'ece-allocator', 'elasticsearch', 'kibana']);
    for (const raw of actors) {
      const a = normalizeEceActor(raw);
      if (a && !ECK_ONLY_ACTORS.has(a)) set.add(a);
    }
    return [...set].filter((a) => a !== 'make').sort((x, y) => actorInfo(x).rank - actorInfo(y).rank);
  }
  const set = new Set<Actor>(['engineer']);
  for (const a of actors) if (a) set.add(a);
  return [...set].sort((x, y) => actorInfo(x).rank - actorInfo(y).rank);
}

/** Full request-path actor list for a view, keeping `make` on ECK flows and omitting `make` on ECE. */
export function actorsForFlow(
  run: RunState | null,
  state: FlowState,
  flow: string | null,
  delivery?: 'argocd' | 'helm' | 'kubectl' | 'ece' | null,
): Actor[] {
  if (isEceFlow(flow, state, run)) {
    const list: (Actor | null)[] = [];
    if (run) {
      for (const s of run.steps) {
        list.push(s.actor);
        for (const n of s.notes) list.push(n.actor ?? null);
      }
    }
    if (state.ece) {
      for (const s of state.ece.steps) list.push(s.actor);
    }
    return railActors(list, 'ece');
  }
  if (run) {
    const list: (Actor | null)[] = [];
    for (const s of run.steps) {
      list.push(s.actor);
      for (const n of s.notes) list.push(n.actor ?? null);
    }
    return railActors(list);
  }
  const guess: Actor[] = ['make', 'kubernetes', 'eck-operator', 'elasticsearch'];
  if (delivery === 'argocd') guess.push('git', 'gitea', 'argocd');
  if (delivery === 'helm') guess.push('helm');
  if (delivery === 'kubectl') guess.push('kubectl');
  if (state.kibana) guess.push('kibana');
  return railActors(guess);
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
  ece: { label: 'ECE', short: 'ECE', path: 'Engineer → API/UI → ECE API → Allocators/zones → Elasticsearch & Kibana' },
};

export function flowInfo(f: FlowName | string | null | undefined): FlowInfo {
  if (!f) return { label: 'Unknown flow', short: '?', path: '' };
  return FLOWS[f] ?? { label: f, short: f, path: '' };
}
