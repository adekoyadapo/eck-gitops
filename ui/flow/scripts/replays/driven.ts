// Simulated cluster state around a list of flow events. The events are pushed
// unchanged (recorded by the Helm path, or written in its formats by a
// synthetic scenario); the state follows what they say:
//
//   note "<pod> going down (was on V[, the elected master])"   roll.sh, a node leaves
//   note "<pod> rejoined|joined the cluster on V"              roll.sh, it is back
//   note "<pod> is running V"                                  GitOps poller, it is back
//   note "<pod> cannot start: <Reason> (image …)"              roll.sh, a stuck Pod
//   note "<kibana pod> going down" / "<kibana pod> ready on V" roll.sh, Kibana replaced
//   step.end details of helm-upgrade, helm-rollback, snapshot, … (scripts/helm/*.sh)
//
// The operator status uses only what ECK 3.6.0 writes into
// status.inProgressOperations.upgrade.nodes (pkg/controller/elasticsearch/
// reconcile/status.go): PENDING; PENDING with a predicate and "Cannot restart
// node because of failed predicate"; DELETED with "Deleting pod for rolling
// upgrade".
import type { ElasticsearchState, EsNode, FlowEvent, KibanaState, PodState } from '../../src/contract.ts';
import { ES_IMAGE, KB_IMAGE, type Sim } from './sim.ts';

const MAX_UNAVAILABLE = 'do_not_restart_healthy_node_if_MaxUnavailable_reached';
const PREDICATE_MESSAGE = 'Cannot restart node because of failed predicate';
const DELETE_MESSAGE = 'Deleting pod for rolling upgrade';

export type Hook = (d: Driver, e: FlowEvent, i: number) => void;

function minor(v: string): number[] {
  return v.split('.').slice(0, 2).map((x) => Number.parseInt(x, 10) || 0);
}

function minorAhead(a: string, b: string): boolean {
  const [am, an] = minor(a);
  const [bm, bn] = minor(b);
  return am > bm || (am === bm && an > bn);
}

export class Driver {
  /** Elasticsearch image set by helm upgrade (bad-tag), null for the default image of spec.version. */
  image: string | null = null;
  private deleting = new Set<string>();
  private shards = new Map<string, number>();
  private esTemplate: ElasticsearchState;
  private kbTemplate: KibanaState | null;
  private delayWatch = false;
  private removing = false;

  readonly sim: Sim;
  readonly events: FlowEvent[];
  readonly hook?: Hook;

  constructor(sim: Sim, events: FlowEvent[], hook?: Hook) {
    this.sim = sim;
    this.events = events;
    this.hook = hook;
    this.esTemplate = structuredClone(sim.state.elasticsearch[0]);
    this.kbTemplate = structuredClone(sim.state.kibana);
    for (const n of this.nodes()) this.shards.set(n.name, n.shards ?? 0);
  }

  run(tailMs = 8000): void {
    this.events.forEach((e, i) => {
      this.sim.advanceTo(this.at(e));
      this.apply(e, i);
      this.hook?.(this, e, i);
      this.sim.push(e);
    });
    this.sim.drain(tailMs);
  }

  at(e: FlowEvent): number {
    return Date.parse(e.ts) - this.sim.base;
  }

  /** The first event after `i` that matches. */
  find(i: number, pred: (e: FlowEvent) => boolean): FlowEvent | undefined {
    for (let j = i + 1; j < this.events.length; j++) if (pred(this.events[j])) return this.events[j];
    return undefined;
  }

  // ── State access ───────────────────────────────────────────────────────────

  es(): ElasticsearchState | undefined {
    return this.sim.state.elasticsearch[0];
  }

  nodes(): EsNode[] {
    return this.es()?.nodeSets.flatMap((s) => s.nodes) ?? [];
  }

  node(name: string): EsNode | undefined {
    return this.nodes().find((n) => n.name === name);
  }

  desiredImage(): string {
    return this.image ?? `${ES_IMAGE}:${this.es()?.specVersion}`;
  }

  // ── Events ─────────────────────────────────────────────────────────────────

  private apply(e: FlowEvent, i: number): void {
    if (e.type === 'note' && e.detail) this.note(e, i);
    if (e.type === 'step.start' && e.step) this.stepStart(e.step, i);
    if (e.type === 'step.end' && e.step && e.status === 'ok') this.stepOk(e.step, e.detail ?? '', i);
  }

  private note(e: FlowEvent, i: number): void {
    const d = e.detail!;
    const es = this.es()?.name ?? 'es01';
    const kb = this.sim.state.kibana?.name ?? 'kb01';
    let m = d.match(/^(\S+) going down \(was on ([^,)]+)/);
    if (m && m[1].startsWith(`${es}-es-`)) return this.esDown(m[1], i);
    if (m && m[1].startsWith(`${kb}-kb-`)) return this.kbDown(m[1], i);
    m = d.match(/^(\S+) (?:rejoined|joined) the cluster on (\S+)$/) ?? d.match(/^(\S+) is running (\S+)$/);
    if (m && m[1].startsWith(`${es}-es-`)) return this.esUp(m[1], m[2]);
    m = d.match(/^(\S+) ready on (\S+)$/);
    if (m && m[1].startsWith(`${kb}-kb-`)) return this.kbReady(m[1], m[2]);
    m = d.match(/^(\S+) cannot start: (\w+)/);
    if (m) this.stuck(m[1], m[2]);
  }

  private stepStart(step: string, i: number): void {
    const s = this.sim;
    const app = s.state.app;
    const end = this.find(i, (x) => x.type === 'step.end' && x.step === step);
    if (step === 'snapshot' && s.state.snapshots) {
      const name = end?.detail?.match(/Snapshot (\S+) SUCCESS/)?.[1] ?? 'pre-upgrade';
      s.state.snapshots.latest = { name, state: 'IN_PROGRESS', startTime: s.iso(), endTime: null, indices: s.state.snapshots.latest?.indices ?? 16 };
    }
    if (step === 'app-stop' && app) s.at(s.t + 1000, () => (app.desiredReplicas = 0));
    if (step === 'app-start' && app) s.at(s.t + 1000, () => (app.desiredReplicas = 1));
    if (step === 'stack-remove') this.removeStack();
    if (step === 'start-elasticsearch') this.createNodes(end ? this.at(end) : s.t + 60_000);
    if (step === 'start-kibana') this.createKibana(i);
  }

  private stepOk(step: string, detail: string, i: number): void {
    const s = this.sim;
    const app = s.state.app;
    if (step === 'snapshot' && s.state.snapshots?.latest) {
      s.state.snapshots.latest = { ...s.state.snapshots.latest, state: 'SUCCESS', endTime: s.iso() };
      s.state.snapshots.count += 1;
    }
    const mode = this.events.slice(0, i).findLast((x) => x.type === 'step.start' && x.step === step)?.command?.match(/helm-traffic-(peak|offpeak|pause)/)?.[1];
    if (mode && app) app.trafficMode = mode as 'peak' | 'offpeak' | 'pause';
    if (step === 'app-stop' && app) app.readyReplicas = 0;
    if (step === 'app-start' && app) {
      app.readyReplicas = 1;
      app.trafficMode = 'peak';
    }
    if (step === 'helm-upgrade') this.helmUpgrade(detail, i);
    if (step === 'helm-rollback') this.helmRollback(detail, i);
    if (step === 'stack-remove') this.stackRemoved();
    if (step === 'stack-install') this.stackInstalled(i);
    if (step === 'restore') this.restored();
    if (step === 'start-kibana') this.helmRevision(this.stackRevision() + 1, 'Upgrade complete');
    this.refresh();
  }

  // ── Helm ───────────────────────────────────────────────────────────────────

  stackRevision(): number {
    return this.sim.state.helm?.releases.find((r) => r.name === 'eck-stack')?.revision ?? 0;
  }

  helmRevision(revision: number, description: string): void {
    const h = this.sim.state.helm;
    if (!h) return;
    const rel = h.releases.find((r) => r.name === 'eck-stack');
    if (rel) Object.assign(rel, { revision, status: 'deployed', updated: this.sim.iso() });
    for (const x of h.history) if (x.release === 'eck-stack' && x.status === 'deployed') x.status = 'superseded';
    h.history.push({ release: 'eck-stack', revision, status: 'deployed', chart: rel?.chart ?? 'eck-stack-0.21.0', description, updated: this.sim.iso() });
  }

  setSpec(version: string): void {
    const es = this.es();
    if (!es) return;
    if (es.specVersion !== version) {
      es.specVersion = version;
      es.generation = (es.generation ?? 1) + 1;
      this.sim.at(this.sim.t + 2000, () => {
        const cur = this.es();
        if (cur) cur.observedGeneration = cur.generation;
      });
    }
  }

  private helmUpgrade(detail: string, i: number): void {
    const rev = detail.match(/eck-stack revision (\d+) → (\d+)/);
    if (rev) this.helmRevision(Number(rev[2]), 'Upgrade complete');
    const spec = detail.match(/spec\.version (\S+) → ([^;,\s]+)/);
    this.image = detail.match(/image (\S+?);/)?.[1] ?? this.image;
    if (spec) {
      this.setSpec(spec[2]);
      if (this.sim.state.kibana) this.sim.state.kibana.specVersion = spec[2];
      this.watchKibanaDelay();
    }
    if (/Kibana setting that does not exist/.test(detail)) this.breakKibana(i);
    this.refresh();
  }

  private helmRollback(detail: string, i: number): void {
    const m = detail.match(/revision (\d+), a copy of revision (\d+) \(Elasticsearch (\S+), Kibana ([^)\s]+)\)/);
    if (!m) return;
    this.helmRevision(Number(m[1]), `Rollback to ${m[2]}`);
    this.image = null;
    this.setSpec(m[3]);
    if (this.sim.state.kibana) this.sim.state.kibana.specVersion = m[4];
    // ECK may delete an unhealthy Pod even when maxUnavailable is reached.
    for (const n of this.nodes()) {
      if (n.image === this.desiredImage() || (n.ready && n.lifecycle === 'running')) continue;
      this.sim.at(this.sim.t + 2000, () => this.esDown(n.name, i));
    }
    const kb = this.sim.state.kibana;
    const broken = kb?.pods.find((p) => !p.ready);
    if (kb && broken) {
      this.sim.at(this.sim.t + 3000, () => {
        broken.lifecycle = 'terminating';
        this.sim.k8s('Normal', 'Killing', `pod/${broken.name}`, 'Stopping container kibana', 'kubelet');
      });
      this.sim.at(this.sim.t + 8000, () => (kb.pods = kb.pods.filter((p) => p.name !== broken.name)));
    }
    this.refresh();
  }

  // ── Elasticsearch nodes ───────────────────────────────────────────────────

  esDown(pod: string, i: number): void {
    const s = this.sim;
    const es = this.es();
    const n = this.node(pod);
    if (!es || !n) return;
    const back = this.find(i, (x) => x.type === 'note' && x.target === pod && /cluster on|is running|cannot start/.test(x.detail ?? ''));
    const t0 = s.t;
    const t1 = back ? this.at(back) : t0 + 90_000;
    const span = Math.max(20_000, t1 - t0);
    const stuck = /cannot start: \w*Image/.test(back?.detail ?? '');
    n.lifecycle = 'terminating';
    n.ready = false;
    this.deleting.add(pod);
    const shards = this.shards.get(pod) ?? 0;
    if (es.cluster && shards && n.joined) {
      es.cluster.unassignedShards += shards;
      es.cluster.activeShards -= shards;
    }
    s.k8s('Normal', 'Killing', `pod/${pod}`, 'Stopping container elasticsearch', 'kubelet');
    this.refresh();

    const gone = t0 + Math.min(8000, span * 0.1);
    s.at(gone, () => {
      const set = es.nodeSets.find((x) => x.nodes.some((y) => y.name === pod));
      if (!set) return;
      const leaving = set.nodes.find((y) => y.name === pod)!;
      set.nodes = set.nodes.filter((y) => y.name !== pod);
      this.deleting.delete(pod);
      if (leaving.isElectedMaster) this.elect(pod, i);
      this.refresh();
    });
    s.at(gone + 2000, () => {
      const set = es.nodeSets.find((x) => pod.startsWith(`${x.statefulSet}-`));
      if (!set) return;
      const image = this.desiredImage();
      set.nodes.push({
        ...n,
        phase: 'Pending',
        ready: false,
        lifecycle: 'pending',
        image,
        version: es.specVersion,
        esVersion: null,
        joined: false,
        isElectedMaster: false,
        restarts: 0,
        startedAt: null,
        shards: 0,
      });
      delete set.nodes[set.nodes.length - 1].reason;
      set.nodes.sort((a, b) => a.name.localeCompare(b.name, 'en', { numeric: true }));
      s.k8s('Normal', 'SuccessfulCreate', `statefulset/${set.statefulSet}`, `create Pod ${pod} in StatefulSet ${set.statefulSet} successful`, 'statefulset-controller');
      s.k8s('Normal', 'Scheduled', `pod/${pod}`, `Successfully assigned ${es.namespace}/${pod} to ${n.k8sNode}`, 'default-scheduler');
      this.refresh();
    });
    s.at(gone + 4000, () => {
      const p = this.node(pod);
      if (!p || p.lifecycle !== 'pending') return;
      p.lifecycle = 'pulling';
      s.k8s('Normal', 'Pulling', `pod/${pod}`, `Pulling image "${p.image}"`, 'kubelet');
    });
    if (stuck) return;
    s.at(gone + 4000 + Math.min(25_000, span * 0.25), () => {
      const p = this.node(pod);
      if (!p || p.lifecycle !== 'pulling') return;
      p.lifecycle = 'starting';
      p.phase = 'Running';
      p.startedAt = s.iso();
      s.k8s('Normal', 'Pulled', `pod/${pod}`, `Successfully pulled image "${p.image}"`, 'kubelet');
      s.k8s('Normal', 'Started', `pod/${pod}`, 'Started container elasticsearch', 'kubelet');
    });
  }

  esUp(pod: string, version: string): void {
    const es = this.es();
    const p = this.node(pod);
    if (!es || !p) return;
    Object.assign(p, { lifecycle: 'running', phase: 'Running', ready: true, joined: true, esVersion: version, version, startedAt: p.startedAt ?? this.sim.iso() });
    delete p.reason;
    const shards = this.shards.get(pod) ?? 0;
    p.shards = shards || undefined;
    if (es.cluster && shards) {
      const back = Math.min(shards, es.cluster.unassignedShards);
      es.cluster.unassignedShards -= back;
      es.cluster.initializingShards += back;
      this.sim.at(this.sim.t + 5000, () => {
        if (!es.cluster) return;
        const init = Math.min(back, es.cluster.initializingShards);
        es.cluster.initializingShards -= init;
        es.cluster.activeShards += init;
        this.refresh();
      });
    }
    if (!this.nodes().some((n) => n.isElectedMaster) && p.roles.includes('master')) p.isElectedMaster = true;
    this.refresh();
  }

  private stuck(pod: string, reason: string): void {
    const s = this.sim;
    const es = this.es();
    const p = this.node(pod) ?? this.sim.state.kibana?.pods.find((x) => x.name === pod);
    if (!p) {
      if (pod.startsWith(`${this.sim.state.kibana?.name ?? 'kb01'}-kb-`)) this.addKibanaPod(pod, 'crashloop', reason);
      return;
    }
    p.ready = false;
    p.reason = reason;
    if (/Image/i.test(reason)) {
      p.lifecycle = 'image-error';
      p.phase = 'Pending';
      s.k8s('Warning', 'Failed', `pod/${pod}`, `Failed to pull image "${p.image}": not found`, 'kubelet');
      s.k8s('Warning', 'Failed', `pod/${pod}`, `Error: ${reason}`, 'kubelet');
      s.at(s.t + 20_000, () => {
        if (p.lifecycle !== 'image-error') return;
        p.reason = 'ImagePullBackOff';
        s.k8s('Normal', 'BackOff', `pod/${pod}`, `Back-off pulling image "${p.image}"`, 'kubelet');
      });
    } else {
      p.lifecycle = 'crashloop';
      p.restarts = Math.max(p.restarts, 2);
      s.k8s('Warning', 'BackOff', `pod/${pod}`, `Back-off restarting failed container ${es && this.node(pod) ? 'elasticsearch' : 'kibana'}`, 'kubelet');
    }
    this.refresh();
  }

  private elect(leaving: string, i: number): void {
    const next = this.find(i, (x) => x.type === 'note' && /the elected master\)$/.test(x.detail ?? ''))?.target;
    const candidates = this.nodes().filter((n) => n.roles.includes('master') && n.joined && n.name !== leaving);
    const pick = candidates.find((n) => n.name === next) ?? candidates[0];
    if (pick) pick.isElectedMaster = true;
  }

  /** Recomputes what ECK and Elasticsearch derive from the nodes. */
  refresh(): void {
    const es = this.es();
    if (!es || this.removing) return;
    const nodes = this.nodes();
    const desired = es.nodeSets.reduce((n, set) => n + set.desiredCount, 0);
    const healthy = (n: EsNode) => n.lifecycle === 'running' && n.ready;
    const unhealthy = nodes.filter((n) => !healthy(n)).length + Math.max(0, desired - nodes.length);
    const image = this.desiredImage();
    const outdated = nodes.filter((n) => n.image !== image);
    es.upgradeInProgress = outdated
      .map((n) => {
        if (this.deleting.has(n.name)) return { name: n.name, status: 'DELETED', message: DELETE_MESSAGE };
        if (healthy(n) && unhealthy > 0) return { name: n.name, status: 'PENDING', predicate: MAX_UNAVAILABLE, message: PREDICATE_MESSAGE };
        return { name: n.name, status: 'PENDING' };
      })
      .sort((a, b) => a.name.localeCompare(b.name));
    es.availableNodes = nodes.filter(healthy).length;
    const running = nodes.filter((n) => n.joined && n.esVersion).map((n) => n.esVersion!);
    const labels = nodes.map((n) => n.version).filter((v): v is string => !!v);
    es.statusVersion = labels.length ? labels.sort((a, b) => a.localeCompare(b, 'en', { numeric: true }))[0] : null;
    if (es.cluster) {
      es.cluster.numberOfNodes = nodes.filter((n) => n.joined).length;
      const total = es.cluster.activeShards + es.cluster.unassignedShards + es.cluster.initializingShards;
      es.cluster.activeShardsPercent = total ? Math.round((es.cluster.activeShards / total) * 1000) / 10 : 100;
    }
    if (!nodes.some((n) => n.joined)) es.health = 'unknown';
    else if (es.cluster && (es.cluster.unassignedShards > 0 || es.cluster.initializingShards > 0)) es.health = 'yellow';
    else es.health = 'green';
    const done = !outdated.length && unhealthy === 0 && running.length === desired && running.every((v) => v === es.specVersion);
    const was = es.phase;
    es.phase = done ? 'Ready' : 'ApplyingChanges';
    if (done !== (was === 'Ready')) {
      es.conditions = es.conditions.map((c) => {
        if (c.type === 'RunningDesiredVersion') {
          return done
            ? { type: c.type, status: 'True', message: `All nodes are running version ${es.specVersion}`, lastTransitionTime: this.sim.iso() }
            : { type: c.type, status: 'False', lastTransitionTime: this.sim.iso() };
        }
        if (c.type === 'ReconciliationComplete') return { type: c.type, status: done ? 'True' : 'False', lastTransitionTime: this.sim.iso() };
        return c;
      });
    }
  }

  // ── Kibana ─────────────────────────────────────────────────────────────────

  /** ECK's AllowVersion (association/conf.go): a newer major or minor waits for Elasticsearch. */
  kibanaHeld(): boolean {
    const kb = this.sim.state.kibana;
    const running = this.nodes().filter((n) => n.joined && n.esVersion).map((n) => n.esVersion!);
    if (!kb || !running.length) return false;
    const lowest = running.sort((a, b) => a.localeCompare(b, 'en', { numeric: true }))[0];
    return minorAhead(kb.specVersion, lowest) && kb.statusVersion !== kb.specVersion;
  }

  private watchKibanaDelay(): void {
    if (this.delayWatch) return;
    const tick = () => {
      const kb = this.sim.state.kibana;
      if (!kb || !this.kibanaHeld()) {
        this.delayWatch = false;
        return;
      }
      this.sim.k8s('Warning', 'Delayed', `kibana/${kb.name}`, `Delaying deployment of version ${kb.specVersion} since the referenced elasticsearch is not upgraded yet`, 'kibana-controller');
      this.sim.at(this.sim.t + 30_000, tick);
    };
    this.delayWatch = true;
    this.sim.at(this.sim.t + 1000, tick);
  }

  private kbDown(pod: string, i: number): void {
    const kb = this.sim.state.kibana;
    const ready = this.find(i, (x) => x.type === 'note' && /ready on/.test(x.detail ?? '') && !!x.target?.startsWith(`${kb?.name}-kb-`));
    this.kbReplace(pod, ready?.target ?? null, ready ? this.at(ready) : this.sim.t + 50_000);
  }

  /** Recreate strategy: the old Pod stops before the new one starts; `newPod` is ready at `t1`. */
  kbReplace(pod: string, newPod: string | null, t1: number, markReady = false): void {
    const s = this.sim;
    const kb = s.state.kibana;
    const old = kb?.pods.find((p) => p.name === pod);
    if (!kb || !old) return;
    const span = Math.max(15_000, t1 - s.t);
    old.lifecycle = 'terminating';
    old.ready = false;
    kb.health = 'red';
    s.k8s('Normal', 'Killing', `pod/${pod}`, 'Stopping container kibana', 'kubelet');
    s.at(s.t + Math.min(6000, span * 0.15), () => (kb.pods = kb.pods.filter((p) => p.name !== pod)));
    if (!newPod) return;
    s.at(s.t + Math.min(8000, span * 0.2), () => {
      kb.pods.push({ ...old, name: newPod, phase: 'Pending', ready: false, lifecycle: 'pending', image: `${KB_IMAGE}:${kb.specVersion}`, version: kb.specVersion, restarts: 0, startedAt: null });
      s.k8s('Normal', 'Scheduled', `pod/${newPod}`, `Successfully assigned ${kb.namespace}/${newPod} to ${old.k8sNode}`, 'default-scheduler');
    });
    s.at(s.t + span * 0.45, () => {
      const p = kb.pods.find((x) => x.name === newPod);
      if (!p) return;
      Object.assign(p, { lifecycle: 'starting', phase: 'Running', startedAt: s.iso() });
      s.k8s('Normal', 'Started', `pod/${newPod}`, 'Started container kibana', 'kubelet');
    });
    if (markReady) s.at(t1, () => this.kbReady(newPod, kb.specVersion));
  }

  kbReady(pod: string, version: string): void {
    const kb = this.sim.state.kibana;
    const p = kb?.pods.find((x) => x.name === pod);
    if (!kb || !p) return;
    Object.assign(p, { lifecycle: 'running', phase: 'Running', ready: true, version, image: `${KB_IMAGE}:${version}` });
    kb.statusVersion = version;
    kb.health = 'green';
  }

  private addKibanaPod(name: string, lifecycle: PodState['lifecycle'], reason?: string): PodState | undefined {
    const kb = this.sim.state.kibana;
    if (!kb) return undefined;
    const base = kb.pods[0];
    const pod: PodState = {
      name,
      phase: lifecycle === 'pending' ? 'Pending' : 'Running',
      ready: false,
      lifecycle,
      image: `${KB_IMAGE}:${kb.specVersion}`,
      version: kb.specVersion,
      restarts: lifecycle === 'crashloop' ? 3 : 0,
      k8sNode: base?.k8sNode ?? null,
      startedAt: lifecycle === 'pending' ? null : this.sim.iso(),
      ...(reason ? { reason } : {}),
    };
    kb.pods.push(pod);
    return pod;
  }

  /** A Kibana config change: RollingUpdate keeps the old Pod while the new one cannot start. */
  private breakKibana(i: number): void {
    const s = this.sim;
    const note = this.find(i, (x) => x.type === 'note' && /cannot start/.test(x.detail ?? ''));
    if (!note?.target) return;
    const name = note.target;
    s.at(s.t + 3000, () => {
      this.addKibanaPod(name, 'pending');
      s.k8s('Normal', 'ScalingReplicaSet', `deployment/${s.state.kibana?.name}-kb`, `Scaled up replica set ${name.replace(/-[^-]+$/, '')} to 1`, 'deployment-controller');
    });
    s.at(s.t + 9000, () => {
      const p = s.state.kibana?.pods.find((x) => x.name === name);
      if (!p) return;
      Object.assign(p, { lifecycle: 'starting', phase: 'Running', startedAt: s.iso() });
      s.k8s('Normal', 'Started', `pod/${name}`, 'Started container kibana', 'kubelet');
    });
  }

  // ── Remove, reinstall, restore ─────────────────────────────────────────────

  private removeStack(): void {
    const s = this.sim;
    s.at(s.t + 2000, () => {
      this.removing = true;
      const es = this.es();
      if (es) es.upgradeInProgress = [];
      for (const n of this.nodes()) {
        n.lifecycle = 'terminating';
        n.ready = false;
      }
      for (const p of s.state.kibana?.pods ?? []) {
        p.lifecycle = 'terminating';
        p.ready = false;
      }
      s.k8s('Normal', 'Killing', `pod/${this.nodes()[0]?.name ?? 'es01-es-master-0'}`, 'Stopping container elasticsearch', 'kubelet');
      this.refresh();
    });
  }

  private stackRemoved(): void {
    const s = this.sim;
    s.state.elasticsearch = [];
    s.state.kibana = null;
    const h = s.state.helm;
    if (h) {
      h.releases = h.releases.filter((r) => r.name !== 'eck-stack');
      h.history = h.history.filter((x) => x.release !== 'eck-stack');
    }
  }

  private stackInstalled(i: number): void {
    const s = this.sim;
    const start = this.events.slice(0, i + 1).reverse().find((x) => x.type === 'step.start' && x.step === 'stack-install');
    const version = start?.title?.match(/on (\S+)$/)?.[1] ?? this.esTemplate.specVersion;
    const es = structuredClone(this.esTemplate);
    for (const set of es.nodeSets) set.nodes = [];
    Object.assign(es, { specVersion: version, statusVersion: null, phase: 'ApplyingChanges', health: 'unknown', availableNodes: 0, upgradeInProgress: [], generation: 1, observedGeneration: 1, docs: 0 });
    if (es.cluster) Object.assign(es.cluster, { numberOfNodes: 0, activeShards: 0, initializingShards: 0, unassignedShards: 0, activeShardsPercent: 0 });
    s.state.elasticsearch = [es];
    this.image = null;
    this.removing = false;
    const h = s.state.helm;
    if (h && !h.releases.some((r) => r.name === 'eck-stack')) {
      const chart = this.esChart();
      h.releases.unshift({ name: 'eck-stack', namespace: 'elastic-stack', chart, appVersion: '', revision: 1, status: 'deployed', updated: s.iso() });
      h.history.push({ release: 'eck-stack', revision: 1, status: 'deployed', chart, description: 'Install complete', updated: s.iso() });
    }
  }

  private esChart(): string {
    return 'eck-stack-0.21.0';
  }

  private createNodes(endT: number): void {
    const s = this.sim;
    const es = this.es();
    if (!es) return;
    const template = this.esTemplate;
    s.at(s.t + 3000, () => {
      for (const set of es.nodeSets) {
        const from = template.nodeSets.find((x) => x.name === set.name)?.nodes ?? [];
        set.nodes = from.map((n) => ({
          ...n,
          phase: 'Pending',
          ready: false,
          lifecycle: 'pending',
          image: `${ES_IMAGE}:${es.specVersion}`,
          version: es.specVersion,
          esVersion: null,
          joined: false,
          isElectedMaster: false,
          restarts: 0,
          startedAt: null,
          shards: 0,
        }));
      }
      s.k8s('Normal', 'SuccessfulCreate', `statefulset/${es.name}-es-master`, `create Pod ${es.name}-es-master-0 in StatefulSet ${es.name}-es-master successful`, 'statefulset-controller');
      this.refresh();
    });
    s.at(s.t + 9000, () => {
      for (const n of this.nodes()) Object.assign(n, { lifecycle: 'starting', phase: 'Running', startedAt: s.iso() });
    });
    s.at(Math.max(s.t + 12_000, endT - 1000), () => {
      for (const n of this.nodes()) Object.assign(n, { lifecycle: 'running', ready: true, joined: true, esVersion: es.specVersion, shards: undefined });
      const m0 = this.nodes().find((n) => n.roles.includes('master'));
      if (m0) m0.isElectedMaster = true;
      if (es.cluster) Object.assign(es.cluster, { activeShards: 6, unassignedShards: 0, initializingShards: 0 });
      this.refresh();
    });
  }

  private restored(): void {
    const es = this.es();
    if (!es) return;
    for (const n of this.nodes()) {
      const shards = this.shards.get(n.name) ?? 0;
      n.shards = shards || undefined;
    }
    if (es.cluster && this.esTemplate.cluster) es.cluster.activeShards = this.esTemplate.cluster.activeShards;
    es.docs = this.esTemplate.docs;
  }

  private createKibana(i: number): void {
    const s = this.sim;
    const es = this.es();
    const tpl = this.kbTemplate;
    const ready = this.find(i, (x) => x.type === 'note' && /ready on/.test(x.detail ?? ''));
    if (!tpl || !es || !ready?.target) return;
    const name = ready.target;
    const t1 = this.at(ready);
    s.at(s.t + 4000, () => {
      s.state.kibana = { ...structuredClone(tpl), specVersion: es.specVersion, statusVersion: null, health: 'red', pods: [] };
      this.addKibanaPod(name, 'pending');
    });
    s.at(s.t + Math.min(20_000, (t1 - s.t) * 0.4), () => {
      const p = s.state.kibana?.pods[0];
      if (p) Object.assign(p, { lifecycle: 'starting', phase: 'Running', startedAt: s.iso() });
    });
  }
}

/** Builds the state around `events`; `hook` adds what a flow does beyond these rules. */
export function drive(sim: Sim, events: FlowEvent[], hook?: Hook, tailMs?: number): Driver {
  const d = new Driver(sim, events, hook);
  d.run(tailMs);
  return d;
}
