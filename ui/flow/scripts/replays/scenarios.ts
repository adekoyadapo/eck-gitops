// The shipped replays. Four follow a run the Helm path recorded
// (fixtures/real/helm-events.jsonl): its events are replayed unchanged and only
// the cluster state around them is simulated (driven.ts). Two are synthetic
// runs written in the formats of the real scripts, and one of those is
// hypothetical. The recorded patch run that failed is shipped as events only.
import type { FlowEvent, FlowName, FlowState, PlanStep, Replay } from '../../src/contract.ts';
import { emptyState } from '../../src/lib/parse.ts';
import { drive, type Hook } from './driven.ts';
import { lastEventBefore, realPlanStep, realRun } from './real.ts';
import { Script } from './script.ts';
import { Sim, finish } from './sim.ts';
import { gitopsInitial, helmInitial, type HelmStart } from './topologies.ts';

interface Meta {
  id: string;
  title: string;
  basedOn?: string;
  note?: string;
}

function build(meta: Meta, events: FlowEvent[], initial: FlowState, hook?: Hook, tailMs = 8000): Replay {
  const start = events[0];
  const data = start.data ?? {};
  const str = (v: unknown) => (typeof v === 'string' && v ? v : undefined);
  const sim = new Sim({
    id: meta.id,
    title: meta.title,
    flow: start.flow as FlowName,
    kind: str(data.kind) ?? 'upgrade',
    scenario: str(data.scenario),
    from: str(data.from),
    to: str(data.to),
    recordedAt: start.ts,
    runId: start.run_id,
    initial,
  });
  drive(sim, events, hook, tailMs);
  return finish(sim, { ...(meta.basedOn ? { basedOn: meta.basedOn } : {}), ...(meta.note ? { note: meta.note } : {}) });
}

/** The Helm path's state when a recorded run started, from what that run and the ones before it say. */
function helmStartOf(runId: string, o: Partial<HelmStart> = {}): FlowState {
  const ev = realRun(runId);
  const start = ev[0];
  const detail = (re: RegExp) => ev.map((e) => e.detail?.match(re)).find(Boolean) ?? null;
  const revision = detail(/(?:release eck-stack is at revision|eck-stack revision) (\d+)/);
  const before = detail(/before \d+% \(\d+ failed of (\d+)\)/);
  const snapshot = lastEventBefore(runId, /Snapshot (\S+) SUCCESS/);
  return helmInitial({
    version: String(start.data?.from),
    at: start.ts,
    eckStackRevision: revision ? Number(revision[1]) : 1,
    elected: ev.find((e) => e.type === 'note' && /the elected master\)$/.test(e.detail ?? ''))?.target,
    kibanaPod: ev.find((e) => e.type === 'note' && /^kb01-kb-\S+ going down/.test(e.detail ?? ''))?.target,
    appTotal: before ? Number(before[1]) : undefined,
    ...(snapshot ? { snapshot: { name: snapshot.match[1], at: snapshot.event.ts } } : {}),
    ...o,
  });
}

// ── Recorded runs, simulated cluster ─────────────────────────────────────────

const AFTER_MAJOR = { elected: 'es01-es-master-1', kibanaPod: 'kb01-kb-5f4cb84966-z922h' };

export function helmMajor(): Replay {
  const run = '20261220-141134';
  return build(
    { id: 'helm-major-8.19.26-9.4.10', title: 'Helm: major upgrade 8.19.26 → 9.4.10 under offpeak traffic', basedOn: run },
    realRun(run),
    helmStartOf(run),
  );
}

export function helmBadTag(): Replay {
  const run = '20261220-143010';
  return build(
    { id: 'helm-scenario-bad-tag', title: 'Helm scenario: Elasticsearch image tag that does not exist, then helm rollback', basedOn: run },
    realRun(run),
    helmStartOf(run, AFTER_MAJOR),
  );
}

export function helmKibanaFail(): Replay {
  const run = '20261220-143349';
  return build(
    { id: 'helm-scenario-kibana-fail', title: 'Helm scenario: a values change breaks Kibana only, then helm rollback', basedOn: run },
    realRun(run),
    helmStartOf(run, AFTER_MAJOR),
  );
}

export function helmRestoreDrill(): Replay {
  const run = '20261220-143652';
  return build(
    {
      id: 'helm-scenario-restore-rollback',
      title: 'Helm scenario: completed upgrade declared broken, reinstall and restore',
      basedOn: run,
      note: 'The recorded drill ended failed: make helm-app-start did not report the app healthy, so the last checks were skipped.',
    },
    realRun(run),
    helmStartOf(run, { ...AFTER_MAJOR, appTotal: 141_000 }),
  );
}

// ── Recorded run, events only ────────────────────────────────────────────────

/** A recorded run with nothing simulated: the frames carry no cluster state. */
export function helmPatchFailedRecorded(): Replay {
  const run = '20261220-135648';
  const events = realRun(run);
  const base = Date.parse(events[0].ts);
  const at = (e: FlowEvent) => Date.parse(e.ts) - base;
  const state = (ts: string): FlowState => ({ ...emptyState(), mode: 'live', flow: 'helm', generatedAt: ts });
  const times = [...new Set(events.map(at))];
  const end = at(events.at(-1)!);
  return {
    v: 1,
    meta: {
      id: 'helm-patch-8.19.5-8.19.26-recorded',
      title: 'Helm: patch 8.19.5 → 8.19.26 that failed at the wait step (recorded)',
      flow: 'helm',
      kind: String(events[0].data?.kind ?? 'patch'),
      from: String(events[0].data?.from),
      to: String(events[0].data?.to),
      source: 'recorded',
      recordedAt: events[0].ts,
      durationMs: end,
      outcome: 'failed',
      basedOn: run,
      note: 'Step events only: no cluster state was captured for this run.',
    },
    frames: times.map((t) => ({ t, state: state(new Date(base + t).toISOString().replace(/\.\d{3}Z$/, 'Z')) })),
    events: events.map((e) => {
      const { seq: _seq, ...rest } = e;
      void _seq;
      return { ...rest, t: at(e) };
    }),
  };
}

// ── Synthetic: GitOps patch ──────────────────────────────────────────────────

/** flow_gitops_plan_upgrade es01 <to> (flow-bridge scripts/lib/flow_events.sh), verbatim. */
function gitopsPlan(to: string): PlanStep[] {
  return [
    { id: 'validate-images', title: 'Check target images exist', actor: 'make', target: 'es01', explain: `Confirms the ${to} images are on the registry before Git or Argo CD are touched.` },
    { id: 'preflight', title: 'Run upgrade preflight', actor: 'make', target: 'es01', explain: 'Checks cluster health and deprecations, and records baseline document counts to compare after the upgrade.' },
    { id: 'snapshot', title: 'Take pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', explain: 'A fresh snapshot in MinIO is the only way back once nodes run the new version: Elasticsearch cannot be downgraded in place.' },
    { id: 'scratch-branch', title: 'Create scratch branch', actor: 'git', explain: 'The change is made on a disposable scratch branch cut from the revision Argo CD is tracking now.' },
    { id: 'git-push', title: 'Bump the version and push', actor: 'git', target: 'es01', explain: 'One commit changes the version in charts/eck-stack/values.yaml and is pushed to Gitea: Git is the desired state.' },
    { id: 'traffic', title: 'Switch traffic to the upgrade profile', actor: 'app', target: 'search-demo', explain: 'The demo app keeps searching and indexing during the roll, so the upgrade is tested under load.' },
    { id: 'argocd-sync', title: 'Sync Argo CD to the scratch branch', actor: 'argocd', explain: 'Argo CD is pointed at the scratch branch and synced by hand: PreSync checks, then the stack in waves, then PostSync verification.' },
    { id: 'roll-elasticsearch', title: 'Roll Elasticsearch nodes', actor: 'eck-operator', target: 'es01', explain: 'The ECK operator restarts one node at a time on the new version, waiting for the cluster to recover between nodes.' },
    { id: 'roll-kibana', title: 'Upgrade Kibana', actor: 'eck-operator', target: 'kb01', explain: 'Kibana is in a later sync wave, so it is only replaced once Elasticsearch is healthy on the new version.' },
    { id: 'verify', title: 'Verify health, versions and documents', actor: 'make', target: 'es01', explain: 'Every node must report the new version, health must be green and document counts must match the baseline.' },
    { id: 'app-start', title: 'Report traffic and return to peak', actor: 'app', target: 'search-demo', explain: "Compares the app's failures and latency before and after, then returns it to peak traffic." },
  ];
}

export function gitopsPatch(): Replay {
  const from = '8.19.5';
  const to = '8.19.26';
  const run = '20261219-150000';
  const branch = `scratch/${run}`;
  const sc = new Script('gitops', run, '2026-12-19T15:00:00Z');
  const downs: { pod: string; ms: number }[] = [];

  sc.runStart({ title: `Upgrade es01 from ${from} to ${to}`, kind: 'patch', command: 'make patch', from, to, plan: gitopsPlan(to) });
  sc.note(null, `Upgrading es01 from ${from} to ${to} (patch)`);
  sc.wait(1).bareStart('validate-images', { command: `bash scripts/validate_version.sh ${to}` });
  sc.wait(8).bareEnd('validate-images', 'ok');
  sc.bareStart('preflight', { command: 'bash scripts/upgrade_preflight.sh' });
  sc.wait(12).bareEnd('preflight', 'ok');
  sc.bareStart('snapshot', { command: 'bash scripts/upgrade_snapshot.sh' });
  sc.wait(6).bareEnd('snapshot', 'ok');
  sc.bareStart('scratch-branch', { command: `bash scripts/scratch_branch.sh ${run}` });
  sc.wait(3).bareEnd('scratch-branch', 'ok', `${branch} from main`);
  sc.bareStart('git-push', { command: 'bash scripts/upgrade_push.sh' });
  sc.wait(5).bareEnd('git-push', 'ok', `${from} -> ${to} on ${branch}`);
  sc.bareStart('traffic', { command: 'bash scripts/traffic.sh offpeak' });
  sc.wait(3).bareEnd('traffic', 'ok', 'traffic mode offpeak');
  sc.bareStart('argocd-sync', { command: `bash scripts/upgrade_sync.sh ${run}` });
  sc.wait(17).bareStart('roll-elasticsearch', { actor: 'eck-operator', target: 'es01' });
  for (const pod of ['es01-es-default-2', 'es01-es-default-1', 'es01-es-default-0']) {
    sc.wait(4);
    downs.push({ pod, ms: sc.now });
    sc.wait(92).note('roll-elasticsearch', `${pod} is running ${to}`, 'eck-operator', pod);
  }
  sc.wait(5).bareEnd('roll-elasticsearch', 'ok', `all es01 nodes on ${to}`);
  sc.wait(6).bareStart('roll-kibana', { actor: 'eck-operator', target: 'kb01' });
  sc.wait(58).bareEnd('roll-kibana', 'ok', `kb01 on ${to}`);
  sc.wait(22).bareEnd('argocd-sync', 'ok', `synced to ${branch}`);
  sc.wait(1).bareStart('verify', { command: 'bash scripts/verify_gates.sh' });
  sc.wait(12).bareEnd('verify', 'ok', `es01 on ${to}`);
  sc.bareStart('app-start', { command: 'bash scripts/traffic.sh peak' });
  sc.wait(4).bareEnd('app-start', 'ok');
  sc.runEnd('ok');

  const initial = gitopsInitial(from, '2026-12-18T09:12:00Z', '2026-12-19T02:00:00Z');
  const base = Date.parse(sc.events[0].ts);
  const hook: Hook = (d, e, i) => {
    const s = d.sim;
    const argo = s.state.argocd!;
    const res = (kind: string, name: string) => argo.resources.find((r) => r.kind === kind && r.name === name);
    const job = (name: string, phase: string) => {
      const r = res('Job', name);
      if (r) r.hookPhase = phase;
      else argo.resources.unshift({ kind: 'Job', name, status: 'Synced', health: null, syncWave: null, hookPhase: phase });
    };
    if (e.type === 'step.start' && e.step === 'snapshot' && s.state.snapshots?.latest) s.state.snapshots.latest.name = `upgrade-snapshot-es01-${run}`;
    if (e.type === 'step.end' && e.step === 'scratch-branch') s.state.git!.scratchBranches.push(branch);
    if (e.type === 'step.end' && e.step === 'traffic' && s.state.app) s.state.app.trafficMode = 'offpeak';
    if (e.type === 'step.start' && e.step === 'argocd-sync') {
      Object.assign(argo, { targetRevision: branch, syncStatus: 'OutOfSync', healthStatus: 'Progressing', operationPhase: 'Running', operationMessage: 'waiting for completion of hook batch/Job/eck-stack-presync' });
      s.state.git!.targetRevision = branch;
      for (const kind of ['Elasticsearch', 'Kibana']) {
        const r = res(kind, kind === 'Kibana' ? 'kb01' : 'es01');
        if (r) r.status = 'OutOfSync';
      }
      s.at(s.t + 2000, () => job('eck-stack-presync', 'Running'));
      s.at(s.t + 14_000, () => {
        job('eck-stack-presync', 'Succeeded');
        argo.operationMessage = 'waiting for healthy state of elasticsearch.k8s.elastic.co/Elasticsearch/es01';
        const r = res('Elasticsearch', 'es01');
        if (r) Object.assign(r, { status: 'Synced', health: 'Progressing' });
        d.setSpec(to);
        d.refresh();
      });
      for (const x of downs) s.at(x.ms - base, () => d.esDown(x.pod, i));
    }
    if (e.type === 'step.start' && e.step === 'roll-kibana') {
      const es01 = res('Elasticsearch', 'es01');
      if (es01) es01.health = 'Healthy';
      const kbr = res('Kibana', 'kb01');
      if (kbr) Object.assign(kbr, { status: 'Synced', health: 'Progressing' });
      argo.operationMessage = 'waiting for healthy state of kibana.k8s.elastic.co/Kibana/kb01';
      const kb = s.state.kibana!;
      kb.specVersion = to;
      const end = d.find(i, (x) => x.type === 'step.end' && x.step === 'roll-kibana');
      d.kbReplace(kb.pods[0].name, 'kb01-kb-7d5c9f6b8-m2vkq', (end ? d.at(end) : s.t + 55_000) - 3000, true);
    }
    if (e.type === 'step.end' && e.step === 'roll-kibana') {
      const kbr = res('Kibana', 'kb01');
      if (kbr) kbr.health = 'Healthy';
      argo.operationMessage = 'waiting for completion of hook batch/Job/eck-stack-postsync';
      s.at(s.t + 1000, () => job('eck-stack-postsync', 'Running'));
    }
    if (e.type === 'step.end' && e.step === 'argocd-sync') {
      job('eck-stack-postsync', 'Succeeded');
      Object.assign(argo, { syncStatus: 'Synced', healthStatus: 'Healthy', operationPhase: 'Succeeded', operationMessage: 'successfully synced (all tasks run)', revision: '9b41d7a' });
    }
  };
  return build({ id: 'gitops-patch-8.19.5-8.19.26', title: 'GitOps: patch es01 8.19.5 → 8.19.26 through Argo CD' }, sc.events, initial, hook);
}

// ── Synthetic: Helm patch with the app stopped ───────────────────────────────

const PATCH_RUN = '20261220-135648';
const DRILL_RUN = '20261220-143652';
const MAJOR_RUN = '20261220-141134';

/** "data-2 15:01:05→15:02:42, …" as in the roll summaries of scripts/helm/stack.sh. */
function rollOrder(sc: Script, rolls: { pod: string; down: number; up: number }[]): string {
  return rolls.map((r) => `${r.pod.replace(/^es01-es-/, '')} ${sc.clock(r.down)}→${sc.clock(r.up)}`).join(', ');
}

export function helmPatchAppStopped(): Replay {
  const from = '8.19.5';
  const to = '8.19.26';
  const run = '20261219-160000';
  const snap = 'pre-upgrade-8.19.5-to-8.19.26-20261219t160012z';
  const docs = 'orders 12558, logs 16614';
  const sc = new Script('helm', run, '2026-12-19T16:00:00Z');
  const appStop: PlanStep = {
    id: 'app-stop',
    title: 'Stop the app',
    actor: 'helm',
    target: 'search-demo',
    explain: 'Scales search-demo to zero through its Helm release (replicas=0), so nothing writes to Elasticsearch while it changes.',
  };
  const plan = [
    realPlanStep(PATCH_RUN, 'resolve'),
    realPlanStep(PATCH_RUN, 'images'),
    realPlanStep(PATCH_RUN, 'preflight'),
    appStop,
    realPlanStep(PATCH_RUN, 'snapshot'),
    realPlanStep(PATCH_RUN, 'helm-upgrade'),
    realPlanStep(PATCH_RUN, 'roll-elasticsearch'),
    realPlanStep(PATCH_RUN, 'roll-kibana'),
    realPlanStep(PATCH_RUN, 'verify'),
    realPlanStep(DRILL_RUN, 'app-start'),
    realPlanStep(PATCH_RUN, 'history'),
  ];
  sc.runStart({ title: `Scenario: upgrade ${from} → ${to} with the app stopped`, kind: 'scenario', scenario: 'app-stopped', from, to, plan, actor: 'engineer', command: 'make helm-scenario-app-stopped' });
  sc.start('resolve', 'make helm-upgrade-plan');
  sc.wait(1).end('resolve', 'ok', `Plan: Elasticsearch and Kibana ${from} → ${to} (patch), allowed by config/versions.yaml; release eck-stack is at revision 3`);
  sc.start('images', 'make helm-upgrade-images');
  sc.wait(8).end('images', 'ok', `Both images exist: elasticsearch/elasticsearch:${to}, kibana/kibana:${to}`);
  sc.start('preflight', 'make helm-upgrade-preflight');
  sc.wait(2).end('preflight', 'ok', `Preflight passed: es01 green with 6 nodes on ${from}, Kibana available, snapshot repository verified, 0 critical and 0 warning deprecation(s)`);
  sc.start('app-stop', 'make helm-app-stop');
  sc.wait(2).end('app-stop', 'ok', 'search-demo stopped (0 replicas): search-demo-0.1.0 revision 4 (deployed)');
  sc.start('snapshot', 'make helm-upgrade-snapshot');
  sc.wait(4).end('snapshot', 'ok', `Snapshot ${snap} SUCCESS on ${from}; documents before the upgrade: ${docs}`);
  sc.start('helm-upgrade', 'make helm-upgrade-apply');
  sc.wait(3).end('helm-upgrade', 'ok', `helm upgrade returned: eck-stack revision 3 → 4, spec.version ${from} → ${to}; the operator now rolls the nodes`);
  sc.start('roll-elasticsearch', 'make helm-stack-wait-es');
  const elected: Record<string, string> = { 'es01-es-master-2': 'es01-es-master-1', 'es01-es-master-1': 'es01-es-master-0' };
  const rolls: { pod: string; down: number; up: number }[] = [];
  let master = 'es01-es-master-2';
  for (const n of ['data-2', 'data-1', 'data-0', 'master-2', 'master-1', 'master-0']) {
    const pod = `es01-es-${n}`;
    sc.wait(rolls.length ? 1 : 2);
    const down = sc.now;
    sc.note('roll-elasticsearch', `${pod} going down (was on ${from}${pod === master ? ', the elected master' : ''})`, 'eck-operator', pod);
    if (pod === master) master = elected[pod] ?? 'es01-es-master-2';
    if (n === 'data-2') {
      sc.wait(20).note('roll-elasticsearch', `kb01-kb-64944948c8-5x5w8 going down (was on ${from})`, 'eck-operator', 'kb01-kb-64944948c8-5x5w8');
      sc.wait(55).note('roll-elasticsearch', `kb01-kb-6f7b8d9c54-wq3zp ready on ${to}`, 'eck-operator', 'kb01-kb-6f7b8d9c54-wq3zp');
      sc.wait(21);
    } else sc.wait(n.startsWith('master') ? 93 : 96);
    sc.note('roll-elasticsearch', `${pod} ${n === 'data-2' ? 'joined' : 'rejoined'} the cluster on ${to}`, 'eck-operator', pod);
    rolls.push({ pod, down, up: sc.now });
  }
  sc.wait(1).end('roll-elasticsearch', 'ok', `Elasticsearch es01 green: 6 nodes on ${to} (3 master, 3 data); 6 node(s) restarted in order: ${rollOrder(sc, rolls)}`);
  sc.start('roll-kibana', 'make helm-stack-wait-kb');
  sc.wait(1).end('roll-kibana', 'ok', `Kibana kb01 available on ${to}`);
  sc.start('verify', 'make helm-upgrade-verify');
  sc.wait(5).end('verify', 'ok', `Verified on ${to}: 6 nodes, green, Kibana available; documents before ${docs}, after ${docs}; index and search smoke test passed`);
  sc.start('app-start', 'make helm-app-start');
  sc.wait(24).end('app-start', 'ok', 'search-demo healthy at http://search.127-0-0-1.sslip.io (traffic peak): search-demo-0.1.0 revision 5 (deployed)');
  sc.start('history', 'make helm-history');
  sc.wait(2).end('history', 'ok', `eck-stack revision 4 (deployed) holds Elasticsearch ${to}; nodes run ${to}; history saved to generated/helm/runs/${run}/helm-history.txt`);
  sc.runEnd('ok', `Scenario app-stopped: upgraded ${from} → ${to} with the app stopped; document counts unchanged across the upgrade; app started again (${sc.elapsed()})`);

  const initial = helmInitial({
    version: from,
    at: sc.events[0].ts,
    eckStackRevision: 3,
    elected: 'es01-es-master-2',
    snapshot: { name: 'baseline-8.19.5-20261219t140000z', at: '2026-12-19T14:00:00Z' },
    appTotal: 61_300,
  });
  return build({ id: 'helm-scenario-app-stopped', title: 'Helm scenario: patch 8.19.5 → 8.19.26 with the app stopped' }, sc.events, initial);
}

// ── Synthetic and hypothetical: a node crash-loops mid-roll ──────────────────

export function helmMidRollCrash(): Replay {
  const from = '9.4.10';
  const to = '9.5.8';
  const runA = '20261221-100000';
  const runB = '20261221-101000';
  const snap = 'pre-upgrade-9.4.10-to-9.5.8-20261221t100020z';
  const docs = 'orders 23310, logs 24102';
  const a = new Script('helm', runA, '2026-12-21T10:00:00Z');
  const planA = [
    realPlanStep(MAJOR_RUN, 'resolve'),
    realPlanStep(DRILL_RUN, 'images'),
    realPlanStep(DRILL_RUN, 'preflight'),
    realPlanStep(MAJOR_RUN, 'traffic'),
    realPlanStep(DRILL_RUN, 'snapshot'),
    realPlanStep(DRILL_RUN, 'helm-upgrade'),
    realPlanStep(DRILL_RUN, 'roll-elasticsearch'),
    realPlanStep(DRILL_RUN, 'roll-kibana'),
    realPlanStep(DRILL_RUN, 'verify'),
    realPlanStep(MAJOR_RUN, 'traffic-report'),
    realPlanStep(MAJOR_RUN, 'traffic-restore'),
    realPlanStep(MAJOR_RUN, 'history'),
  ];
  a.runStart({ title: `Upgrade es01 ${from} → ${to} (minor)`, kind: 'upgrade', from, to, plan: planA, actor: 'engineer', command: 'make helm-upgrade' });
  a.start('resolve', 'make helm-upgrade-plan');
  a.wait(2).end('resolve', 'ok', `Plan: Elasticsearch and Kibana ${from} → ${to} (minor), allowed by config/versions.yaml; release eck-stack is at revision 2`);
  a.start('images', 'make helm-upgrade-images');
  a.wait(7).end('images', 'ok', `Both images exist: elasticsearch/elasticsearch:${to}, kibana/kibana:${to}`);
  a.start('preflight', 'make helm-upgrade-preflight');
  a.wait(3).end('preflight', 'ok', `Preflight passed: es01 green with 6 nodes on ${from}, Kibana available, snapshot repository verified, 23 critical and 3 warning deprecation(s)`);
  a.start('traffic', 'make helm-traffic-offpeak');
  a.wait(8).end('traffic', 'ok', 'Traffic offpeak: the app reports mode offpeak (after 6s)');
  a.start('snapshot', 'make helm-upgrade-snapshot');
  a.wait(5).end('snapshot', 'ok', `Snapshot ${snap} SUCCESS on ${from}; documents before the upgrade: ${docs}`);
  a.start('helm-upgrade', 'make helm-upgrade-apply');
  a.wait(3).end('helm-upgrade', 'ok', `helm upgrade returned: eck-stack revision 2 → 3, spec.version ${from} → ${to}; the operator now rolls the nodes`);
  a.start('roll-elasticsearch', 'make helm-stack-wait-es');
  for (const n of ['data-2', 'data-1']) {
    const pod = `es01-es-${n}`;
    a.wait(2).note('roll-elasticsearch', `${pod} going down (was on ${from})`, 'eck-operator', pod);
    a.wait(95).note('roll-elasticsearch', `${pod} rejoined the cluster on ${to}`, 'eck-operator', pod);
  }
  const stuck = 'es01-es-data-0';
  a.wait(2).note('roll-elasticsearch', `${stuck} going down (was on ${from})`, 'eck-operator', stuck);
  a.wait(70).note('roll-elasticsearch', `${stuck} cannot start: CrashLoopBackOff (image elasticsearch/elasticsearch:${to})`, 'eck-operator', stuck);
  const why = `Rollout of es01 is stuck: ${stuck} cannot start: CrashLoopBackOff for 120s (image docker.elastic.co/elasticsearch/elasticsearch:${to}). Nodes still serving: master-0 ${from}, data-1 ${to}, data-2 ${to}, master-1 ${from}, master-2 ${from}`;
  a.wait(120).end('roll-elasticsearch', 'failed', why, 'exit code 1, ');
  a.skipRest(`step roll-elasticsearch failed — ${why}`);
  a.runEnd('failed', `make helm-upgrade: step roll-elasticsearch failed — ${why}`);

  const b = new Script('helm', runB, a.iso(a.now + 188_000));
  const named = (s: PlanStep) => ({ ...s, explain: s.explain?.replace('the snapshot taken before the upgrade', snap) });
  const planB = [
    named(realPlanStep(DRILL_RUN, 'restore-check')),
    { id: 'app-stop', title: 'Stop the app', actor: 'helm' as const, target: 'search-demo', explain: 'Scales search-demo to zero through its Helm release (replicas=0), so nothing writes to Elasticsearch while it changes.' },
    realPlanStep(DRILL_RUN, 'stack-remove'),
    realPlanStep(DRILL_RUN, 'stack-install'),
    realPlanStep(DRILL_RUN, 'start-elasticsearch'),
    realPlanStep(DRILL_RUN, 'snapshot-repo'),
    named(realPlanStep(DRILL_RUN, 'restore')),
    realPlanStep(DRILL_RUN, 'verify-restore'),
    realPlanStep(DRILL_RUN, 'start-kibana'),
    realPlanStep(DRILL_RUN, 'app-start'),
    realPlanStep(DRILL_RUN, 'verify-restored', 'verify'),
    realPlanStep(DRILL_RUN, 'access'),
    realPlanStep(DRILL_RUN, 'history'),
  ];
  b.runStart({ title: `Roll back by restore: reinstall ${from} and restore ${snap}`, kind: 'rollback', to: from, plan: planB, actor: 'engineer', command: 'make helm-rollback-restore' });
  b.start('restore-check', 'make helm-restore-check');
  b.wait(1).end('restore-check', 'ok', `Restore point: reinstall ${from} (nodes now run ${from} ${to}); snapshot ${snap} is SUCCESS, taken on ${from}; baseline ${docs}`);
  b.start('app-stop', 'make helm-app-stop');
  b.wait(2).end('app-stop', 'ok', 'search-demo stopped (0 replicas): search-demo-0.1.0 revision 12 (deployed)');
  b.start('stack-remove', 'make helm-stack-remove');
  b.wait(58).end('stack-remove', 'ok', 'Release eck-stack removed; pods and data volumes deleted in 0m57s');
  b.start('stack-install', `make helm-stack-apply HELM_ES_VERSION=${from} HELM_KB_VERSION=${from} HELM_STACK_KIBANA=0`);
  b.wait(3).end('stack-install', 'ok', `eck-stack applied (Elasticsearch ${from}, Kibana left out): eck-stack-0.21.0 revision 1 (deployed)`);
  b.start('start-elasticsearch', 'make helm-stack-wait-es');
  b.wait(61);
  const started = b.clock();
  for (const n of ['data-0', 'data-1', 'data-2', 'master-0', 'master-2', 'master-1']) {
    b.wait(n === 'master-1' ? 3 : 0).note('start-elasticsearch', `es01-es-${n} joined the cluster on ${from}`, 'eck-operator', `es01-es-${n}`);
  }
  const last = b.clock();
  b.wait(10).end('start-elasticsearch', 'ok', `Elasticsearch es01 green: 6 nodes on ${from} (3 master, 3 data); no serving node was restarted; data-0 started on ${from} at ${started} UTC, data-1 started on ${from} at ${started} UTC, data-2 started on ${from} at ${started} UTC, master-0 started on ${from} at ${started} UTC, master-2 started on ${from} at ${started} UTC, master-1 started on ${from} at ${last} UTC`);
  b.start('snapshot-repo', 'make helm-snapshot-setup');
  b.wait(2).end('snapshot-repo', 'ok', 'Repository minio-s3 verified by 6 nodes; SLM policy eck-helm-critical (daily 01:30, keep 30d)');
  b.start('restore', 'make helm-restore-snapshot');
  b.wait(7).end('restore', 'ok', `Snapshot ${snap} restored into ${from}: 8 workload indices, cluster state and Kibana saved objects; cluster green in 0m06s`);
  b.start('verify-restore', 'make helm-restore-verify');
  b.wait(1).end('verify-restore', 'ok', `No index has fewer documents than the baseline of ${snap} (the app was writing when it was taken): baseline ${docs}, restored ${docs}`);
  b.start('start-kibana', 'make helm-stack');
  b.wait(63).note('start-kibana', `kb01-kb-6d8f7c9b5-r4tzp ready on ${from}`, 'eck-operator', 'kb01-kb-6d8f7c9b5-r4tzp');
  b.wait(1).end('start-kibana', 'ok', `Kibana kb01 available on ${from} with the restored saved objects; eck-stack revision 2`);
  b.start('app-start', 'make helm-app-start');
  b.wait(28).end('app-start', 'ok', 'search-demo healthy at http://search.127-0-0-1.sslip.io (traffic peak): search-demo-0.1.0 revision 13 (deployed)');
  b.start('verify', 'make helm-verify');
  b.wait(2).end('verify', 'ok', `Verified through ingress: Elasticsearch ${from} green (3 master + 3 data), Kibana available, app ok, snapshot ${snap} SUCCESS`);
  b.start('access', 'make helm-creds');
  b.wait(1).end('access', 'ok', 'Access table written to generated/helm/access.txt (https://es01.127-0-0-1.sslip.io, https://kb01.127-0-0-1.sslip.io)');
  b.start('history', 'make helm-history');
  b.wait(2).end('history', 'ok', `eck-stack revision 2 (deployed) holds Elasticsearch ${from}; nodes run ${from}; history saved to generated/helm/runs/${runB}/helm-history.txt`);
  b.runEnd('ok', `make helm-rollback-restore: es01 is on ${from} with the data of ${snap} in ${b.elapsed()}`);

  const initial = helmInitial({
    version: from,
    at: a.events[0].ts,
    eckStackRevision: 2,
    elected: 'es01-es-master-0',
    kibanaPod: 'kb01-kb-5884cd6f46-d9gds',
    snapshot: { name: 'pre-upgrade-9.4.10-to-9.5.8-20261220t203706z', at: '2026-12-20T20:37:10Z' },
    appTotal: 2_400,
  });
  return build(
    {
      id: 'helm-hypothetical-mid-roll-crash',
      title: 'Hypothetical: a node crash-loops mid-roll; reinstall and restore',
      note: 'Hypothetical: no recorded run behind it. A node that will not start on the new version can also be fixed forward; restore is shown because nodes had already started on 9.5.8.',
    },
    [...a.events, ...b.events],
    initial,
  );
}

export const SCENARIOS: (() => Replay)[] = [
  gitopsPatch,
  helmPatchAppStopped,
  helmMajor,
  helmBadTag,
  helmKibanaFail,
  helmRestoreDrill,
  helmMidRollCrash,
  helmPatchFailedRecorded,
];
