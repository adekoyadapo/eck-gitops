// Shipped synthetic/illustrative replays bundled with ui/flow.
// Purely synthetic runs written in the formats of the real scripts (GitOps
// patch through Argo CD, and a hypothetical Helm mid-roll crash and restore).
// Real runs are recorded locally into tools/flow/replays/ via make flow-record.
import type { FlowEvent, FlowName, FlowState, PlanStep, Replay } from '../../src/contract.ts';
import { drive, type Hook } from './driven.ts';
import { Script } from './script.ts';
import { Sim, finish } from './sim.ts';
import { gitopsInitial, helmInitial } from './topologies.ts';

interface Meta {
  id: string;
  title: string;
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
  return finish(sim, meta.note ? { note: meta.note } : {});
}

// ── Synthetic: GitOps patch ──────────────────────────────────────────────────

/** flow_gitops_plan_upgrade es01 <to> (scripts/lib/flow_events.sh), verbatim. */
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

// ── Synthetic and hypothetical: a node crash-loops mid-roll ──────────────────

/** Step catalogue from scripts/helm/plans.sh, parameterised for a synthetic Helm upgrade. */
function helmUpgradePlan(from: string, to: string): PlanStep[] {
  return [
    {
      id: 'resolve',
      title: 'Resolve and validate the target version',
      actor: 'engineer',
      target: 'es01',
      explain: 'Reads the version the nodes run now, picks the target (TARGET_VERSION, or the next step in config/versions.yaml) and checks the path with scripts/version_catalog.py: no downgrade, no skipped major, a 9.x upgrade only from the latest 8.19. Nothing in the cluster changes.',
    },
    {
      id: 'images',
      title: `Confirm the ${to} images exist`,
      actor: 'make',
      target: 'docker.elastic.co',
      explain: `Asks the registry for the Elasticsearch and Kibana images of ${to}. A tag that does not exist would leave the first restarted node unable to start, so it is checked before anything changes.`,
    },
    {
      id: 'preflight',
      title: 'Preflight: health, versions, deprecations',
      actor: 'make',
      target: 'es01',
      explain: `Requires a green cluster with every node on ${from}, a deployed Helm release, an available Kibana, a reachable snapshot repository and data node disks below the low watermark, and reads the deprecation API. Critical deprecations stop a major upgrade.`,
    },
    {
      id: 'traffic',
      title: 'Switch traffic to offpeak',
      actor: 'helm',
      target: 'search-demo',
      explain: 'Sets the traffic mode of search-demo to offpeak through its Helm release. The app keeps indexing and searching during the upgrade, which is how the run measures what clients would see.',
    },
    {
      id: 'snapshot',
      title: 'Take the pre-upgrade snapshot',
      actor: 'elasticsearch',
      target: 'es01',
      explain: `Records the document count of every workload index, then snapshots the indices, Kibana and the cluster state to MinIO and waits for SUCCESS. This snapshot is the only way back once a node has started on ${to}.`,
    },
    {
      id: 'helm-upgrade',
      title: `helm upgrade eck-stack to ${to}`,
      actor: 'helm',
      target: 'eck-stack',
      explain: 'Runs helm upgrade for release eck-stack with the full values and the new version. Helm only changes spec.version of the Elasticsearch and Kibana resources and returns at once; the operator does the rolling restart.',
    },
    {
      id: 'roll-elasticsearch',
      title: `Operator rolls Elasticsearch to ${to}`,
      actor: 'eck-operator',
      target: 'es01',
      explain: `The operator restarts one node at a time: it deletes a pod and takes the next one once the new pod is back in the cluster and its own checks (predicates) allow another restart. Data nodes go first, then master nodes, highest ordinal first. The step reports every node going down and rejoining, and ends when all six nodes run ${to} and the cluster is green. A node that cannot start fails the step.`,
    },
    {
      id: 'roll-kibana',
      title: `Wait for Kibana to be available on ${to}`,
      actor: 'eck-operator',
      target: 'kb01',
      explain: `The operator replaces the Kibana pod. Only when the minor or major version changes does it hold Kibana back until Elasticsearch runs a version Kibana is compatible with; on this stack that is when the Elasticsearch resource reports ${to}. The step ends when Kibana reports available on ${to} through ingress.`,
    },
    {
      id: 'verify',
      title: 'Verify the upgrade',
      actor: 'make',
      target: 'es01',
      explain: `Checks that every node runs ${to}, the cluster is green, no workload index lost documents against the pre-upgrade counts, and that indexing and searching work. Then runs the general verification through ingress.`,
    },
    {
      id: 'traffic-report',
      title: 'Report the app error rate',
      actor: 'app',
      target: 'search-demo',
      explain: 'Compares the app counters from before the run with now: operations that failed, and operations that only succeeded after a retry.',
    },
    {
      id: 'traffic-restore',
      title: 'Return traffic to peak',
      actor: 'helm',
      target: 'search-demo',
      explain: 'Sets the traffic mode of search-demo back to peak through its Helm release.',
    },
    {
      id: 'history',
      title: 'Record helm history',
      actor: 'helm',
      target: 'eck-stack',
      explain: 'Saves helm history of eck-stack and the node table with the run, and prints where the release stands.',
    },
  ];
}

/** Restore plan catalogue from scripts/helm/plans.sh. */
function helmRestorePlan(restoreVersion: string, snap: string): PlanStep[] {
  return [
    {
      id: 'restore-check',
      title: 'Check the restore point',
      actor: 'make',
      target: 'es01',
      explain: `Finds the version and snapshot recorded before the upgrade (${restoreVersion}, ${snap}) and confirms the snapshot is complete. Nothing is removed until this passes.`,
    },
    {
      id: 'app-stop',
      title: 'Stop the app',
      actor: 'helm',
      target: 'search-demo',
      explain: 'Scales search-demo to zero through its Helm release (replicas=0), so nothing writes to Elasticsearch while it changes.',
    },
    {
      id: 'stack-remove',
      title: 'Remove the failed stack',
      actor: 'helm',
      target: 'eck-stack',
      explain: 'Runs helm uninstall for release eck-stack. The operator deletes the Elasticsearch and Kibana pods and their data volumes. MinIO is a separate release: the snapshots stay.',
    },
    {
      id: 'stack-install',
      title: `Install eck-stack again on ${restoreVersion}`,
      actor: 'helm',
      target: 'eck-stack',
      explain: `Installs the release again with the same values at ${restoreVersion}, without Kibana for now: Kibana must not write to its indices while the snapshot is being restored.`,
    },
    {
      id: 'start-elasticsearch',
      title: `Operator starts an empty Elasticsearch ${restoreVersion}`,
      actor: 'eck-operator',
      target: 'es01',
      explain: `The operator creates six new nodes on new volumes. The step ends when the empty cluster is green on ${restoreVersion}.`,
    },
    {
      id: 'snapshot-repo',
      title: 'Register the snapshot repository again',
      actor: 'elasticsearch',
      target: 'es01',
      explain: 'Registers the MinIO bucket as repository minio-s3 on the new cluster and has every node verify it. The snapshots taken by the old cluster are found in it.',
    },
    {
      id: 'restore',
      title: 'Restore the pre-upgrade snapshot',
      actor: 'elasticsearch',
      target: 'es01',
      explain: `Restores ${snap} through the snapshot API: the workload indices and data streams by name, the cluster state (templates, ILM policies), and the system indices of Kibana as the kibana feature state, which is why no Kibana may be running. Waits until every restored shard is active.`,
    },
    {
      id: 'verify-restore',
      title: 'Compare document counts with the snapshot baseline',
      actor: 'make',
      target: 'es01',
      explain: 'Compares the document count of every workload index with the counts recorded when the snapshot was taken.',
    },
    {
      id: 'start-kibana',
      title: 'Bring Kibana back',
      actor: 'helm',
      target: 'kb01',
      explain: 'Runs helm upgrade for eck-stack with Kibana enabled again and waits until it is available. Kibana starts on the restored saved objects.',
    },
    {
      id: 'app-start',
      title: 'Start the app',
      actor: 'helm',
      target: 'search-demo',
      explain: 'Upgrades the search-demo release with at least one replica and the CA and credentials Elasticsearch has now, then waits until it is healthy.',
    },
    {
      id: 'verify',
      title: 'Verify the stack through ingress',
      actor: 'make',
      target: 'es01',
      explain: 'Checks the five Helm releases, the Elasticsearch version and node roles, Kibana, the app and the latest snapshot, all through the ingress hostnames.',
    },
    {
      id: 'access',
      title: 'Refresh URLs and credentials',
      actor: 'make',
      explain: 'A reinstalled stack has a new elastic password and a new CA. Prints the access table again and saves it to generated/helm/access.txt.',
    },
    {
      id: 'history',
      title: 'Record helm history',
      actor: 'helm',
      target: 'eck-stack',
      explain: 'Saves helm history of eck-stack and the node table with the run, and prints where the release stands.',
    },
  ];
}

export function helmMidRollCrash(): Replay {
  const from = '9.4.10';
  const to = '9.5.8';
  const runA = '20261221-100000';
  const runB = '20261221-101000';
  const snap = 'pre-upgrade-9.4.10-to-9.5.8-20261221t100020z';
  const docs = 'orders 23310, logs 24102';
  const a = new Script('helm', runA, '2026-12-21T10:00:00Z');
  const planA = helmUpgradePlan(from, to);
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
  const planB = helmRestorePlan(from, snap);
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
    snapshot: { name: 'baseline-9.4.10-20261221t090000z', at: '2026-12-21T09:00:00Z' },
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
  helmMidRollCrash,
];
