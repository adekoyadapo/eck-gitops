// The illustrative replays shipped with the UI. Timings are compressed but the
// order of operations follows scripts/upgrade.sh (GitOps), the Elastic Stack
// Helm chart docs (Helm) and the ECK operator source. See ui/flow/SOURCES.md.
import type { EsNode, PlanStep, Replay } from '../../src/contract.ts';
import { ES_IMAGE, Sim, finish, kbPod, kibanaPodName, recreateKibana, rollNode } from './sim.ts';
import { gitopsInitial, helmInitial } from './topologies.ts';

const HELM_CHART = 'elastic/eck-stack --version 0.21.0 -n elastic-stack -f helm/values/eck-stack.yaml';

function helmUpgradeCmd(version: string): string {
  return `helm upgrade eck-stack ${HELM_CHART} --set eck-elasticsearch.version=${version} --set eck-kibana.version=${version}`;
}

const EXPLAIN = {
  preflight:
    'Checks the version path against config/versions.yaml, confirms the target image tags exist, and checks cluster health and deprecations before anything changes.',
  snapshot:
    'Writes a snapshot of es01 to the minio-s3 repository in MinIO. Elasticsearch cannot be downgraded in place, so this snapshot is the way back if the upgrade has to be undone.',
  operatorReconcile:
    'The ECK operator sees the new spec.version and updates the StatefulSet templates. ECK uses the OnDelete update strategy, so no Pod changes until the operator itself deletes it.',
  rollHelm:
    'One node at a time: request a restart-type node shutdown, delete the Pod once the shutdown is complete, let the StatefulSet recreate it on the new image, wait for it to rejoin. ECK restarts master-ineligible nodes (data) before master-eligible nodes, one master at a time, highest ordinal first.',
  rollKibana:
    'ECK starts the Kibana upgrade only after Elasticsearch is upgraded. For a version change the operator uses the Recreate strategy, so the old Kibana Pod stops before the new one starts and Kibana is briefly unavailable.',
  helmUpgrade:
    'helm upgrade renders the eck-stack chart with the new eck-elasticsearch.version and eck-kibana.version values and applies the Elasticsearch and Kibana resources. Helm returns once they are applied; the operator does the rolling work afterwards.',
};

function frameKibanaPending(sim: Sim, version: string) {
  sim.kibana().specVersion = version;
}

function setSpec(sim: Sim, esName: string, version: string) {
  const es = sim.es(esName);
  es.specVersion = version;
  es.phase = 'ApplyingChanges';
  es.conditions = es.conditions.map((c) =>
    c.type === 'RunningDesiredVersion' || c.type === 'ReconciliationComplete'
      ? { ...c, status: 'False', lastTransitionTime: sim.iso(), message: c.type === 'RunningDesiredVersion' ? `Upgrading to ${version}` : undefined }
      : c,
  );
}

function settleSpec(sim: Sim, esName: string) {
  const es = sim.es(esName);
  es.phase = 'Ready';
  es.upgradeInProgress = [];
  es.conditions = es.conditions.map((c) =>
    c.type === 'RunningDesiredVersion' || c.type === 'ReconciliationComplete'
      ? { type: c.type, status: 'True', lastTransitionTime: sim.iso() }
      : c,
  );
  sim.refreshCluster(esName);
}

function snapshotStep(sim: Sim, name: string, command: string, tickTraffic = true) {
  sim.stepStart('snapshot', { command });
  const snaps = sim.state.snapshots;
  if (snaps) snaps.latest = { name, state: 'IN_PROGRESS', startTime: sim.iso(), endTime: null, indices: 27 };
  if (tickTraffic) sim.traffic(4);
  sim.wait(4);
  sim.note('snapshot', `Snapshot ${name} started in repository minio-s3`, 'elasticsearch', 'es01');
  if (tickTraffic) sim.traffic(10);
  sim.wait(10);
  if (snaps?.latest) {
    snaps.latest.state = 'SUCCESS';
    snaps.latest.endTime = sim.iso();
    snaps.count += 1;
  }
  sim.note('snapshot', `${name} stored in MinIO (27 indices)`, 'minio', 'minio');
  sim.stepEnd('snapshot', 'ok', { detail: `${name}: SUCCESS, 27 indices` });
  if (tickTraffic) sim.traffic(2);
  sim.wait(2);
}

function helmRelease(sim: Sim, revision: number, status: string, description: string) {
  const h = sim.state.helm;
  if (!h) return;
  const rel = h.releases.find((r) => r.name === 'eck-stack');
  if (rel) {
    rel.revision = revision;
    rel.status = status;
    rel.updated = sim.iso();
  }
  const existing = h.history.find((x) => x.release === 'eck-stack' && x.revision === revision);
  if (existing) {
    existing.status = status;
    existing.description = description;
  } else {
    for (const x of h.history) if (x.release === 'eck-stack' && x.status === 'deployed') x.status = 'superseded';
    h.history.push({ release: 'eck-stack', revision, status, chart: 'eck-stack-0.21.0', description, updated: sim.iso() });
  }
}

function helmUpgradeStep(sim: Sim, version: string, revision: number, command = helmUpgradeCmd(version)) {
  sim.stepStart('helm-upgrade', { command });
  helmRelease(sim, revision, 'pending-upgrade', 'Preparing upgrade');
  sim.traffic(3);
  sim.wait(3);
  setSpec(sim, 'es01', version);
  frameKibanaPending(sim, version);
  sim.note('helm-upgrade', `Applied Elasticsearch es01 and Kibana kb01 with version ${version}`, 'kubernetes', 'es01');
  helmRelease(sim, revision, 'deployed', 'Upgrade complete');
  sim.stepEnd('helm-upgrade', 'ok', { detail: `Release eck-stack revision ${revision} deployed` });
  sim.traffic(2);
  sim.wait(2);
}

function reconcileStep(sim: Sim, esName: string, version: string, sets: string[], queue: string[]) {
  sim.stepStart('operator-reconcile');
  sim.wait(2);
  for (const s of sets) {
    sim.note('operator-reconcile', `Updated StatefulSet ${s} template to ${ES_IMAGE.split('/').pop()}:${version}`, 'eck-operator', esName);
  }
  sim.setUpgradeQueue(esName, queue.map((name) => ({ name, status: 'PENDING' })));
  sim.k8s('Normal', 'Upgrading', `elasticsearch/${esName}`, `Upgrading Elasticsearch to ${version}`, 'elasticsearch-controller');
  sim.traffic(3);
  sim.wait(3);
  sim.stepEnd('operator-reconcile', 'ok', { detail: `${queue.length} Pods scheduled for restart, OnDelete strategy` });
  sim.traffic(1);
  sim.wait(1);
}

function rollAll(sim: Sim, step: string, esName: string, order: string[], to: string, opts: { nextMaster?: Record<string, string>; yellowWhile?: (pod: string) => boolean } = {}) {
  for (let i = 0; i < order.length; i++) {
    rollNode(sim, {
      step,
      esName,
      pod: order[i],
      to,
      pending: order.slice(i + 1),
      nextMaster: opts.nextMaster?.[order[i]],
      stayYellow: opts.yellowWhile?.(order[i]) ?? false,
    });
  }
}

function verifyStep(sim: Sim, command: string, detail: string, seconds = 12) {
  sim.stepStart('verify', { command });
  sim.traffic(seconds / 2);
  sim.wait(seconds / 2);
  sim.note('verify', 'All nodes report the target version; health green; doc counts match', 'make', 'es01');
  sim.traffic(seconds / 2);
  sim.wait(seconds / 2);
  sim.stepEnd('verify', 'ok', { detail });
  sim.wait(2);
}

// ---------------------------------------------------------------------------
// GitOps: patch upgrade 8.19.5 -> 8.19.26, happy path

export function gitopsPatch(): Replay {
  const from = '8.19.5';
  const to = '8.19.26';
  const runId = '20261219-150000';
  const recordedAt = '2026-12-19T15:00:00Z';
  const sim = new Sim({
    id: 'gitops-patch-8.19.5-8.19.26',
    title: 'GitOps patch upgrade 8.19.5 → 8.19.26',
    flow: 'gitops',
    kind: 'patch',
    scenario: 'happy',
    from,
    to,
    recordedAt,
    runId,
    initial: gitopsInitial(from, '2026-12-19T13:10:00Z', '2026-12-19T13:42:00Z'),
  });
  const branch = `scratch/${runId}`;
  const plan: PlanStep[] = [
    { id: 'preflight', title: 'Run upgrade preflight', actor: 'make', target: 'es01', explain: EXPLAIN.preflight },
    { id: 'snapshot', title: 'Take pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', explain: EXPLAIN.snapshot },
    { id: 'scratch-branch', title: 'Create scratch branch', actor: 'git', explain: `Creates ${branch} from the revision Argo CD tracks, so the change is isolated and easy to audit or revert.` },
    { id: 'git-push', title: 'Commit version bump and push', actor: 'git', target: 'gitea', explain: 'Bumps es01 to the target version in charts/eck-stack/values.yaml (a one-line change), commits it and pushes the branch to the in-cluster Gitea.' },
    { id: 'traffic', title: 'Switch search traffic to off-peak', actor: 'app', target: 'search-demo', explain: 'Lowers the search app to about 3 writes and 6 searches per second while nodes restart. The app keeps running and retrying throughout.' },
    { id: 'argocd-sync', title: 'Point Argo CD at the branch and sync', actor: 'argocd', target: 'eck-gitops', explain: 'Sets the Application revision to the scratch branch and runs a manual sync. Argo CD runs the PreSync check, applies es01 in wave 10 and Kibana in wave 20, and runs the PostSync check once everything is healthy.' },
    { id: 'operator-reconcile', title: 'Operator picks up the new version', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.operatorReconcile },
    { id: 'roll-elasticsearch', title: 'Roll es01 nodes one at a time', actor: 'eck-operator', target: 'es01', explain: 'One node at a time: request a restart-type node shutdown, delete the Pod once the shutdown is complete, let the StatefulSet recreate it on the new image, wait for it to rejoin. All three es01 nodes are master-eligible, so ECK goes one master at a time, highest ordinal first.' },
    { id: 'roll-kibana', title: 'Upgrade Kibana', actor: 'eck-operator', target: 'kb01', explain: EXPLAIN.rollKibana },
    { id: 'postsync', title: 'PostSync verification hook', actor: 'argocd', target: 'es01', explain: 'The wave 30 Job checks that every node runs the target version, health is green, document counts match and smoke queries pass. A failure marks the sync as failed.' },
    { id: 'verify', title: 'Run verification gates', actor: 'make', target: 'es01', explain: 'make verify-gates re-checks health, versions, document counts and the app error rate from the workstation.' },
    { id: 'traffic-restore', title: 'Restore peak traffic', actor: 'app', target: 'search-demo', explain: 'Puts the search app back to peak load (about 30 writes and 60 searches per second).' },
  ];
  sim.runStart(plan);
  sim.wait(1);

  sim.stepStart('preflight', { command: 'bash scripts/upgrade_preflight.sh' });
  sim.traffic(3);
  sim.wait(3);
  sim.note('preflight', `Upgrade path ${from} → ${to} is a valid patch step (config/versions.yaml)`, 'make', 'es01');
  sim.traffic(4);
  sim.wait(4);
  sim.note('preflight', `Image tags elasticsearch:${to} and kibana:${to} exist`, 'make', 'es01');
  sim.traffic(3);
  sim.wait(3);
  sim.stepEnd('preflight', 'ok', { detail: 'Health green, no critical deprecations, images present' });
  sim.wait(1);

  snapshotStep(sim, `upgrade-snapshot-${runId}`, 'bash scripts/upgrade_snapshot.sh');

  sim.stepStart('scratch-branch', { command: `make scratch-branch RUN_ID=${runId}` });
  sim.traffic(2);
  sim.wait(2);
  sim.state.git!.scratchBranches = [branch];
  sim.stepEnd('scratch-branch', 'ok', { detail: `${branch} created from main` });
  sim.wait(1);

  sim.stepStart('git-push', { command: `make upgrade-push RUN_ID=${runId}` });
  sim.traffic(3);
  sim.wait(3);
  sim.note('git-push', `Committed "upgrade(es01): ${from} -> ${to} (run ${runId})"`, 'git', 'gitea');
  sim.traffic(2);
  sim.wait(2);
  sim.stepEnd('git-push', 'ok', { detail: `Pushed ${branch} to gitea` });
  sim.wait(1);

  sim.stepStart('traffic', { command: 'scripts/traffic.sh offpeak' });
  sim.wait(2);
  sim.state.app!.trafficMode = 'offpeak';
  sim.stepEnd('traffic', 'ok', { detail: 'search-app-traffic ConfigMap set to offpeak' });
  sim.traffic(1);
  sim.wait(1);

  const argo = sim.state.argocd!;
  sim.stepStart('argocd-sync', { command: `bash scripts/upgrade_sync.sh ${runId}` });
  argo.targetRevision = branch;
  argo.syncStatus = 'OutOfSync';
  sim.state.git!.targetRevision = branch;
  sim.note('argocd-sync', `argocd app set eck-gitops --revision ${branch}`, 'argocd', 'eck-gitops');
  sim.traffic(3);
  sim.wait(3);
  argo.operationPhase = 'Running';
  argo.revision = '9b71d04';
  argo.operationMessage = 'waiting for completion of hook batch/Job/eck-stack-presync';
  argo.resources.unshift({ kind: 'Job', name: 'eck-stack-presync', status: 'Synced', health: 'Progressing', syncWave: '0', hookPhase: 'Running' });
  sim.note('argocd-sync', 'PreSync hook (wave 0): health, relocating shards, fresh snapshot, image check', 'argocd', 'es01');
  sim.traffic(8);
  sim.wait(8);
  argo.resources[0] = { ...argo.resources[0], health: 'Healthy', hookPhase: 'Succeeded' };
  argo.operationMessage = 'waiting for healthy state of elasticsearch.k8s.elastic.co/Elasticsearch/es01';
  setSpec(sim, 'es01', to);
  const es01Res = argo.resources.find((r) => r.name === 'es01')!;
  es01Res.status = 'Synced';
  es01Res.health = 'Progressing';
  sim.note('argocd-sync', `Wave 10 applied: Elasticsearch es01 spec.version=${to}`, 'argocd', 'es01');
  sim.traffic(2);
  sim.wait(2);

  reconcileStep(sim, 'es01', to, ['es01-es-default'], ['es01-es-default-2', 'es01-es-default-1', 'es01-es-default-0']);

  sim.stepStart('roll-elasticsearch');
  sim.wait(1);
  rollAll(sim, 'roll-elasticsearch', 'es01', ['es01-es-default-2', 'es01-es-default-1', 'es01-es-default-0'], to, {
    nextMaster: { 'es01-es-default-1': 'es01-es-default-0', 'es01-es-default-0': 'es01-es-default-2' },
  });
  settleSpec(sim, 'es01');
  es01Res.health = 'Healthy';
  sim.stepEnd('roll-elasticsearch', 'ok', { detail: `3 of 3 nodes on ${to}, health green` });
  sim.traffic(2);
  sim.wait(2);

  argo.operationMessage = 'waiting for healthy state of kibana.k8s.elastic.co/Kibana/kb01';
  sim.note('argocd-sync', `Wave 15: es02 unchanged. Wave 20 applied: Kibana kb01 spec.version=${to}`, 'argocd', 'kb01');
  const kbRes = argo.resources.find((r) => r.name === 'kb01')!;
  kbRes.health = 'Progressing';
  sim.stepStart('roll-kibana');
  recreateKibana(sim, 'roll-kibana', to, kibanaPodName(runId, 1));
  kbRes.health = 'Healthy';
  sim.stepEnd('roll-kibana', 'ok', { detail: `kb01 on ${to}, health green` });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('postsync', { command: 'Job eck-stack-postsync (hook PostSync, wave 30)' });
  argo.operationMessage = 'waiting for completion of hook batch/Job/eck-stack-postsync';
  argo.resources.push({ kind: 'Job', name: 'eck-stack-postsync', status: 'Synced', health: 'Progressing', syncWave: '30', hookPhase: 'Running' });
  sim.traffic(6);
  sim.wait(6);
  sim.note('postsync', `All es01 nodes on ${to}; Kibana status available; doc counts and smoke queries pass`, 'argocd', 'es01');
  sim.traffic(6);
  sim.wait(6);
  argo.resources[argo.resources.length - 1] = { ...argo.resources[argo.resources.length - 1], health: 'Healthy', hookPhase: 'Succeeded' };
  argo.syncStatus = 'Synced';
  argo.healthStatus = 'Healthy';
  argo.operationPhase = 'Succeeded';
  argo.operationMessage = 'successfully synced (all tasks run)';
  sim.stepEnd('postsync', 'ok', { detail: 'PostSync Job succeeded' });
  sim.stepEnd('argocd-sync', 'ok', { detail: `Synced to ${branch}, Healthy` });
  sim.traffic(2);
  sim.wait(2);

  verifyStep(sim, 'make verify-gates', 'Gates 0–4 passed; app error rate 0.00%');

  sim.stepStart('traffic-restore', { command: 'scripts/traffic.sh peak' });
  sim.wait(2);
  sim.state.app!.trafficMode = 'peak';
  sim.stepEnd('traffic-restore', 'ok', { detail: 'Traffic back to peak' });
  sim.traffic(3);
  sim.wait(3);
  sim.runEnd('ok', `es01 ${from} → ${to}`);
  sim.wait(6);
  return finish(sim);
}

// ---------------------------------------------------------------------------
// Helm: patch 8.19.5 -> 8.19.26 with the app stopped first

const HELM_ROLL_ORDER = ['es01-es-data-2', 'es01-es-data-1', 'es01-es-data-0', 'es01-es-master-2', 'es01-es-master-1', 'es01-es-master-0'];
const HELM_NEXT_MASTER = { 'es01-es-master-0': 'es01-es-master-2' };

export function helmPatchAppStopped(): Replay {
  const from = '8.19.5';
  const to = '8.19.26';
  const runId = '20261219-160000';
  const sim = new Sim({
    id: 'helm-patch-app-stopped',
    title: 'Helm patch upgrade 8.19.5 → 8.19.26, app stopped',
    flow: 'helm',
    kind: 'patch',
    from,
    to,
    recordedAt: '2026-12-19T16:00:00Z',
    runId,
    initial: helmInitial(from, '2026-12-19T14:20:00Z', '2026-12-19T14:50:00Z'),
    seed: 11,
  });
  const plan: PlanStep[] = [
    { id: 'preflight', title: 'Run upgrade preflight', actor: 'make', target: 'es01', explain: EXPLAIN.preflight },
    { id: 'app-stop', title: 'Stop the search app', actor: 'helm', target: 'search-demo', explain: 'Scales search-demo to zero so nothing writes during the upgrade, which gives an exact document count to compare against afterwards.' },
    { id: 'snapshot', title: 'Take pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', explain: EXPLAIN.snapshot },
    { id: 'helm-upgrade', title: 'Upgrade the eck-stack release', actor: 'helm', target: 'es01', explain: EXPLAIN.helmUpgrade },
    { id: 'operator-reconcile', title: 'Operator picks up the new version', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.operatorReconcile },
    { id: 'roll-elasticsearch', title: 'Roll es01: data nodes, then masters', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.rollHelm },
    { id: 'roll-kibana', title: 'Upgrade Kibana', actor: 'eck-operator', target: 'kb01', explain: EXPLAIN.rollKibana },
    { id: 'verify', title: 'Verify versions, health and documents', actor: 'make', target: 'es01', explain: 'Checks that all six nodes and Kibana report the target version, health is green, and the document count equals the count before the upgrade.' },
    { id: 'app-start', title: 'Restart the search app', actor: 'helm', target: 'search-demo', explain: 'Scales search-demo back up and confirms it reads and writes again.' },
  ];
  sim.runStart(plan);
  sim.wait(1);

  sim.stepStart('preflight', { command: 'make helm-preflight' });
  sim.traffic(4);
  sim.wait(4);
  sim.note('preflight', `Upgrade path ${from} → ${to} is a valid patch step`, 'make', 'es01');
  sim.traffic(4);
  sim.wait(4);
  sim.stepEnd('preflight', 'ok', { detail: 'Health green, images present, operator 3.6.0 supports the target' });
  sim.wait(1);

  sim.stepStart('app-stop', { command: 'make helm-app-stop' });
  sim.wait(2);
  const app = sim.state.app!;
  app.desiredReplicas = 0;
  sim.k8s('Normal', 'ScalingReplicaSet', 'deployment/search-demo', 'Scaled down replica set search-demo-5d8f7b9c6 to 0', 'deployment-controller');
  sim.wait(3);
  app.readyReplicas = 0;
  sim.stepEnd('app-stop', 'ok', { detail: 'search-demo scaled to 0' });
  sim.wait(1);

  snapshotStep(sim, `pre-upgrade-${runId}`, 'make helm-snapshot', false);
  helmUpgradeStep(sim, to, 2);
  reconcileStep(sim, 'es01', to, ['es01-es-data', 'es01-es-master'], HELM_ROLL_ORDER);

  sim.stepStart('roll-elasticsearch');
  sim.wait(1);
  rollAll(sim, 'roll-elasticsearch', 'es01', HELM_ROLL_ORDER, to, { nextMaster: HELM_NEXT_MASTER });
  settleSpec(sim, 'es01');
  sim.stepEnd('roll-elasticsearch', 'ok', { detail: `6 of 6 nodes on ${to}, health green` });
  sim.wait(2);

  sim.stepStart('roll-kibana');
  recreateKibana(sim, 'roll-kibana', to, kibanaPodName(runId, 1));
  sim.stepEnd('roll-kibana', 'ok', { detail: `kb01 on ${to}` });
  sim.wait(2);

  verifyStep(sim, 'make helm-verify', 'Versions uniform, health green, 482,310 documents before and after');

  sim.stepStart('app-start', { command: 'make helm-app-start' });
  app.desiredReplicas = 1;
  sim.k8s('Normal', 'ScalingReplicaSet', 'deployment/search-demo', 'Scaled up replica set search-demo-5d8f7b9c6 to 1', 'deployment-controller');
  sim.wait(6);
  app.readyReplicas = 1;
  app.trafficMode = 'peak';
  sim.note('app-start', 'search-demo is reading and writing again', 'app', 'search-demo');
  sim.stepEnd('app-start', 'ok', { detail: 'search-demo 1/1 ready' });
  sim.traffic(3);
  sim.wait(3);
  sim.runEnd('ok');
  sim.wait(6);
  return finish(sim);
}

// ---------------------------------------------------------------------------
// Helm: major 8.19.26 -> 9.4.10 under live traffic

export function helmMajorLive(): Replay {
  const from = '8.19.26';
  const to = '9.4.10';
  const runId = '20261219-170000';
  const sim = new Sim({
    id: 'helm-major-live-traffic',
    title: 'Helm major upgrade 8.19.26 → 9.4.10 under live traffic',
    flow: 'helm',
    kind: 'upgrade',
    from,
    to,
    recordedAt: '2026-12-19T17:00:00Z',
    runId,
    initial: helmInitial(from, '2026-12-19T16:20:00Z', '2026-12-19T16:30:00Z', 2),
    seed: 23,
  });
  const plan: PlanStep[] = [
    { id: 'preflight', title: 'Run major-upgrade preflight', actor: 'make', target: 'es01', explain: 'Confirms es01 is on the latest 8.19 patch (required before 9.x), that 9.4.10 is a supported target in config/versions.yaml, and that the deprecation API reports no critical issues.' },
    { id: 'snapshot', title: 'Take pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', explain: EXPLAIN.snapshot },
    { id: 'helm-upgrade', title: 'Upgrade the eck-stack release', actor: 'helm', target: 'es01', explain: EXPLAIN.helmUpgrade },
    { id: 'operator-reconcile', title: 'Operator picks up the new version', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.operatorReconcile },
    { id: 'roll-elasticsearch', title: 'Roll es01: data nodes, then masters', actor: 'eck-operator', target: 'es01', explain: `${EXPLAIN.rollHelm} During a major upgrade the cluster can be yellow: replicas of primaries on upgraded nodes cannot be placed on nodes still on the old version, and ECK allows restarts to continue in that case.` },
    { id: 'roll-kibana', title: 'Upgrade Kibana', actor: 'eck-operator', target: 'kb01', explain: EXPLAIN.rollKibana },
    { id: 'verify', title: 'Verify versions, health and traffic', actor: 'make', target: 'es01', explain: 'Checks versions, green health, document counts, and that the search app stayed under its error budget the whole time.' },
  ];
  sim.runStart(plan);
  sim.wait(1);

  sim.stepStart('preflight', { command: 'make helm-preflight TARGET_VERSION=9.4.10' });
  sim.traffic(4);
  sim.wait(4);
  sim.note('preflight', `${from} is the latest 8.19 patch; 9.4.10 is an allowed major target`, 'make', 'es01');
  sim.traffic(4);
  sim.wait(4);
  sim.note('preflight', 'GET _migration/deprecations: no critical issues', 'elasticsearch', 'es01');
  sim.traffic(3);
  sim.wait(3);
  sim.stepEnd('preflight', 'ok', { detail: 'Ready for 9.4.10; app stays at peak traffic' });
  sim.traffic(1);
  sim.wait(1);

  snapshotStep(sim, `pre-major-${runId}`, 'make helm-snapshot');
  helmUpgradeStep(sim, to, 3);
  reconcileStep(sim, 'es01', to, ['es01-es-data', 'es01-es-master'], HELM_ROLL_ORDER);

  sim.stepStart('roll-elasticsearch');
  sim.wait(1);
  const dataPods = HELM_ROLL_ORDER.filter((p) => p.includes('-data-'));
  for (let i = 0; i < HELM_ROLL_ORDER.length; i++) {
    const pod = HELM_ROLL_ORDER[i];
    const lastData = pod === dataPods[dataPods.length - 1];
    rollNode(sim, {
      step: 'roll-elasticsearch',
      esName: 'es01',
      pod,
      to,
      pending: HELM_ROLL_ORDER.slice(i + 1),
      nextMaster: HELM_NEXT_MASTER[pod as keyof typeof HELM_NEXT_MASTER],
      stayYellow: pod.includes('-data-') && !lastData,
    });
    if (pod === dataPods[0]) {
      sim.note('roll-elasticsearch', `Cluster stays yellow: replicas of primaries on ${to} nodes cannot be assigned to ${from} nodes`, 'elasticsearch', 'es01');
      sim.wait(1);
    }
  }
  settleSpec(sim, 'es01');
  sim.stepEnd('roll-elasticsearch', 'ok', { detail: `6 of 6 nodes on ${to}, health green` });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('roll-kibana');
  recreateKibana(sim, 'roll-kibana', to, kibanaPodName(runId, 1));
  sim.stepEnd('roll-kibana', 'ok', { detail: `kb01 on ${to}` });
  sim.traffic(2);
  sim.wait(2);

  verifyStep(sim, 'make helm-verify', 'Versions uniform on 9.4.10, health green, app error rate 0.00%');
  sim.runEnd('ok');
  sim.traffic(6);
  sim.wait(6);
  return finish(sim);
}

// ---------------------------------------------------------------------------
// Helm: bad image tag, recovered with helm rollback

function recoverNode(sim: Sim, step: string, esName: string, pod: string, version: string) {
  const es = sim.es(esName);
  const set = es.nodeSets.find((s) => s.nodes.some((n) => n.name === pod))!;
  const node = sim.node(esName, pod)!;
  sim.note(step, `${pod} is not healthy, so the operator deletes it even though maxUnavailable is reached`, 'eck-operator', pod);
  node.lifecycle = 'terminating';
  sim.k8s('Normal', 'Killing', `pod/${pod}`, 'Stopping container elasticsearch', 'kubelet');
  sim.traffic(3);
  sim.wait(3);
  set.nodes = set.nodes.filter((n) => n.name !== pod);
  sim.traffic(2);
  sim.wait(2);
  const fresh: EsNode = { ...node, lifecycle: 'pending', phase: 'Pending', ready: false, joined: false, image: `${ES_IMAGE}:${version}`, version, esVersion: null, startedAt: null, restarts: 0 };
  delete fresh.reason;
  set.nodes.push(fresh);
  set.nodes.sort((a, b) => a.name.localeCompare(b.name, 'en', { numeric: true }));
  sim.note(step, `StatefulSet controller recreated ${pod} from the reverted template`, 'kubernetes', pod);
  sim.k8s('Normal', 'Scheduled', `pod/${pod}`, `Successfully assigned ${es.namespace}/${pod} to ${node.k8sNode}`, 'default-scheduler');
  sim.traffic(2);
  sim.wait(2);
  const p = sim.node(esName, pod)!;
  p.lifecycle = 'starting';
  p.phase = 'Running';
  p.startedAt = sim.iso();
  sim.k8s('Normal', 'Pulled', `pod/${pod}`, `Container image "${ES_IMAGE}:${version}" already present on machine`, 'kubelet');
  sim.traffic(16);
  sim.wait(16);
  p.lifecycle = 'running';
  p.ready = true;
  p.joined = true;
  p.esVersion = version;
  p.shards = 8;
  if (es.cluster) {
    es.cluster.initializingShards = es.cluster.unassignedShards;
    es.cluster.unassignedShards = 0;
  }
  sim.note(step, `${pod} rejoined the cluster on ${version}`, 'elasticsearch', pod);
  sim.refreshCluster(esName);
  sim.traffic(5);
  sim.wait(5);
  if (es.cluster) {
    es.cluster.activeShards += es.cluster.initializingShards;
    es.cluster.initializingShards = 0;
    es.cluster.activeShardsPercent = 100;
  }
  es.health = 'green';
}

export function helmBadTag(): Replay {
  const from = '8.19.5';
  const bad = '8.19.99';
  const runId = '20261219-180000';
  const sim = new Sim({
    id: 'helm-bad-tag-rollback',
    title: 'Helm: bad image tag, recovered with helm rollback',
    flow: 'helm',
    kind: 'scenario',
    scenario: 'bad-tag',
    from,
    to: bad,
    recordedAt: '2026-12-19T18:00:00Z',
    runId,
    initial: helmInitial(from, '2026-12-19T17:30:00Z', '2026-12-19T17:40:00Z'),
    seed: 31,
  });
  sim.state.app!.trafficMode = 'offpeak';
  const plan: PlanStep[] = [
    { id: 'preflight', title: 'Run upgrade preflight', actor: 'make', target: 'es01', explain: 'Normally refuses a tag that does not exist. This scenario skips the image check on purpose to inject the fault.' },
    { id: 'snapshot', title: 'Take pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', explain: EXPLAIN.snapshot },
    { id: 'helm-upgrade', title: `Upgrade the release to ${bad}`, actor: 'helm', target: 'es01', explain: `${EXPLAIN.helmUpgrade} Tag ${bad} does not exist on docker.elastic.co.` },
    { id: 'operator-reconcile', title: 'Operator picks up the new version', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.operatorReconcile },
    { id: 'roll-elasticsearch', title: 'Roll es01: data nodes, then masters', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.rollHelm },
    { id: 'roll-kibana', title: 'Upgrade Kibana', actor: 'eck-operator', target: 'kb01', explain: EXPLAIN.rollKibana },
    { id: 'verify', title: 'Verify versions and health', actor: 'make', target: 'es01', explain: 'Checks which version every node runs and that health is green.' },
  ];
  sim.runStart(plan);
  sim.wait(1);

  sim.stepStart('preflight', { command: 'make helm-scenario-bad-tag' });
  sim.wait(2);
  sim.stepEnd('preflight', 'skipped', { detail: 'Image check skipped on purpose to inject the fault' });
  sim.wait(1);
  snapshotStep(sim, `pre-upgrade-${runId}`, 'make helm-snapshot');
  helmUpgradeStep(sim, bad, 2);
  reconcileStep(sim, 'es01', bad, ['es01-es-data', 'es01-es-master'], HELM_ROLL_ORDER);

  sim.stepStart('roll-elasticsearch');
  sim.wait(1);
  rollNode(sim, { step: 'roll-elasticsearch', esName: 'es01', pod: HELM_ROLL_ORDER[0], to: bad, pending: HELM_ROLL_ORDER.slice(1), fault: 'image-error' });
  sim.traffic(8);
  sim.wait(8);
  sim.note('roll-elasticsearch', 'Operator restarts no other node: es01-es-data-2 is unavailable and maxUnavailable is 1', 'eck-operator', 'es01');
  sim.k8s('Warning', 'Failed', 'pod/es01-es-data-2', 'Error: ImagePullBackOff', 'kubelet');
  sim.traffic(14);
  sim.wait(14);
  sim.stepEnd('roll-elasticsearch', 'failed', { detail: `es01-es-data-2 in ImagePullBackOff: tag ${bad} not found. The other 5 nodes still run ${from}.` });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('helm-rollback', { title: 'Roll back the eck-stack release', actor: 'helm', target: 'es01', command: 'helm rollback eck-stack 1 -n elastic-stack', detail: 'Config-only failure: no node ran the new version, so rolling back the values is enough' });
  sim.traffic(3);
  sim.wait(3);
  helmRelease(sim, 2, 'superseded', 'Upgrade complete');
  helmRelease(sim, 3, 'deployed', 'Rollback to 1');
  setSpec(sim, 'es01', from);
  sim.kibana().specVersion = from;
  sim.note('helm-rollback', `Elasticsearch es01 and Kibana kb01 back to ${from} (revision 3 = revision 1)`, 'kubernetes', 'es01');
  sim.stepEnd('helm-rollback', 'ok', { detail: 'Release eck-stack revision 3 deployed (rollback to 1)' });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('recover-node', { title: 'Operator restores es01-es-data-2', actor: 'eck-operator', target: 'es01-es-data-2' });
  sim.setUpgradeQueue('es01', [{ name: 'es01-es-data-2', status: 'PENDING', message: 'Pod is not ready' }]);
  sim.traffic(2);
  sim.wait(2);
  recoverNode(sim, 'recover-node', 'es01', 'es01-es-data-2', from);
  settleSpec(sim, 'es01');
  sim.stepEnd('recover-node', 'ok', { detail: `es01-es-data-2 back on ${from}; health green` });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('roll-kibana');
  sim.wait(1);
  sim.stepEnd('roll-kibana', 'skipped', { detail: 'Kibana was never touched: the operator holds the Kibana upgrade until Elasticsearch is upgraded' });
  sim.wait(1);
  verifyStep(sim, 'make helm-verify', `All nodes on ${from}, health green, no data lost`, 10);
  sim.runEnd('rolled-back', 'Recovered with helm rollback');
  sim.traffic(6);
  sim.wait(6);
  return finish(sim);
}

// ---------------------------------------------------------------------------
// Helm: upgrade broken part-way, reinstall the previous version and restore

export function helmRestore(): Replay {
  const from = '8.19.26';
  const to = '9.4.10';
  const runId = '20261219-190000';
  const sim = new Sim({
    id: 'helm-mid-upgrade-restore',
    title: 'Helm: upgrade broken part-way, reinstall and restore',
    flow: 'helm',
    kind: 'scenario',
    scenario: 'restore-rollback',
    from,
    to,
    recordedAt: '2026-12-19T19:00:00Z',
    runId,
    initial: helmInitial(from, '2026-12-19T18:20:00Z', '2026-12-19T18:30:00Z', 2),
    seed: 41,
  });
  sim.state.app!.trafficMode = 'offpeak';
  const plan: PlanStep[] = [
    { id: 'preflight', title: 'Run major-upgrade preflight', actor: 'make', target: 'es01', explain: 'Confirms the 8.19.26 → 9.4.10 path and checks deprecations.' },
    { id: 'snapshot', title: 'Take pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', explain: EXPLAIN.snapshot },
    { id: 'helm-upgrade', title: 'Upgrade the eck-stack release', actor: 'helm', target: 'es01', explain: EXPLAIN.helmUpgrade },
    { id: 'operator-reconcile', title: 'Operator picks up the new version', actor: 'eck-operator', target: 'es01', explain: EXPLAIN.operatorReconcile },
    { id: 'roll-elasticsearch', title: 'Roll es01: data nodes, then masters', actor: 'eck-operator', target: 'es01', explain: `${EXPLAIN.rollHelm} This scenario makes the third node fail to start on the new version.` },
    { id: 'roll-kibana', title: 'Upgrade Kibana', actor: 'eck-operator', target: 'kb01', explain: EXPLAIN.rollKibana },
    { id: 'verify', title: 'Verify versions and documents', actor: 'make', target: 'es01', explain: 'Checks versions, health and document counts.' },
  ];
  sim.runStart(plan);
  sim.wait(1);
  sim.stepStart('preflight', { command: 'make helm-scenario-restore' });
  sim.traffic(6);
  sim.wait(6);
  sim.stepEnd('preflight', 'ok', { detail: 'Ready for 9.4.10' });
  sim.wait(1);
  snapshotStep(sim, `pre-major-${runId}`, 'make helm-snapshot');
  const snapDocs = sim.es('es01').docs ?? 0;
  helmUpgradeStep(sim, to, 3);
  reconcileStep(sim, 'es01', to, ['es01-es-data', 'es01-es-master'], HELM_ROLL_ORDER);

  sim.stepStart('roll-elasticsearch');
  sim.wait(1);
  rollNode(sim, { step: 'roll-elasticsearch', esName: 'es01', pod: HELM_ROLL_ORDER[0], to, pending: HELM_ROLL_ORDER.slice(1), stayYellow: true });
  rollNode(sim, { step: 'roll-elasticsearch', esName: 'es01', pod: HELM_ROLL_ORDER[1], to, pending: HELM_ROLL_ORDER.slice(2), stayYellow: true });
  rollNode(sim, { step: 'roll-elasticsearch', esName: 'es01', pod: HELM_ROLL_ORDER[2], to, pending: HELM_ROLL_ORDER.slice(3), fault: 'crashloop' });
  sim.traffic(10, 0.004);
  sim.wait(10);
  sim.stepEnd('roll-elasticsearch', 'failed', { detail: `es01-es-data-0 crash-loops on ${to}. Two data nodes already run ${to} and have written data in the new format, so the values cannot simply be rolled back.` });
  sim.traffic(2, 0.004);
  sim.wait(2);

  sim.stepStart('app-stop', { title: 'Stop the search app', actor: 'helm', target: 'search-demo', command: 'make helm-app-stop', detail: 'No writes while the cluster is replaced' });
  sim.state.app!.desiredReplicas = 0;
  sim.wait(3);
  sim.state.app!.readyReplicas = 0;
  sim.stepEnd('app-stop', 'ok', { detail: 'search-demo scaled to 0' });
  sim.wait(1);

  sim.stepStart('helm-uninstall', { title: 'Remove the broken release', actor: 'helm', target: 'es01', command: 'helm uninstall eck-stack -n elastic-stack', detail: 'Elasticsearch cannot be downgraded in place. The snapshot in MinIO is separate from the cluster and survives.' });
  sim.wait(2);
  const es = sim.es('es01');
  for (const set of es.nodeSets) for (const n of set.nodes) { n.lifecycle = 'terminating'; n.ready = false; }
  for (const p of sim.kibana().pods) { p.lifecycle = 'terminating'; p.ready = false; }
  es.health = 'red';
  es.phase = null;
  sim.kibana().health = 'red';
  sim.note('helm-uninstall', 'Deleted Elasticsearch es01 and Kibana kb01; the operator removes their Pods', 'kubernetes', 'es01');
  helmRelease(sim, 3, 'uninstalled', 'Uninstallation complete');
  sim.wait(8);
  for (const set of es.nodeSets) set.nodes = [];
  sim.kibana().pods = [];
  es.health = 'unknown';
  es.availableNodes = 0;
  es.statusVersion = null;
  es.upgradeInProgress = [];
  es.docs = undefined;
  if (es.cluster) Object.assign(es.cluster, { numberOfNodes: 0, activeShards: 0, initializingShards: 0, unassignedShards: 0, activeShardsPercent: 0 });
  sim.kibana().health = 'unknown';
  sim.stepEnd('helm-uninstall', 'ok', { detail: 'es01 and kb01 removed' });
  sim.wait(2);

  sim.stepStart('reinstall', { title: `Reinstall the stack on ${from}`, actor: 'helm', target: 'es01', command: `helm install eck-stack ${HELM_CHART} --set eck-elasticsearch.version=${from} --set eck-kibana.version=${from}` });
  sim.wait(3);
  helmRelease(sim, 1, 'deployed', 'Install complete');
  sim.state.helm!.history = sim.state.helm!.history.filter((h) => h.release !== 'eck-stack' || h.revision === 1).map((h) => ({ ...h, updated: h.revision === 1 ? sim.iso() : h.updated }));
  es.specVersion = from;
  es.phase = 'ApplyingChanges';
  sim.kibana().specVersion = from;
  sim.note('reinstall', `New Elasticsearch es01 and Kibana kb01 at ${from}`, 'kubernetes', 'es01');
  const agents = ['k3d-eck-helm-agent-0', 'k3d-eck-helm-agent-1', 'k3d-eck-helm-agent-2'];
  for (const set of es.nodeSets) {
    set.nodes = [0, 1, 2].map((i) => ({
      name: `${set.statefulSet}-${i}`, phase: 'Pending', ready: false, lifecycle: 'pending', image: `${ES_IMAGE}:${from}`, version: from,
      restarts: 0, k8sNode: agents[set.name === 'master' ? i : (i + 1) % 3], startedAt: null, roles: set.roles, joined: false, esVersion: null, isElectedMaster: false, shards: 0,
    }));
  }
  sim.wait(3);
  for (const set of es.nodeSets) for (const n of set.nodes) { n.lifecycle = 'starting'; n.phase = 'Running'; n.startedAt = sim.iso(); }
  sim.k8s('Normal', 'Pulled', 'pod/es01-es-master-0', `Container image "${ES_IMAGE}:${from}" already present on machine`, 'kubelet');
  sim.wait(20);
  for (const set of es.nodeSets) for (const n of set.nodes) { n.lifecycle = 'running'; n.ready = true; n.joined = true; n.esVersion = from; n.shards = set.name === 'data' ? 2 : 0; }
  es.nodeSets[0].nodes[1].isElectedMaster = true;
  es.health = 'green';
  es.docs = 0;
  if (es.cluster) Object.assign(es.cluster, { numberOfNodes: 6, activeShards: 6, activeShardsPercent: 100 });
  settleSpec(sim, 'es01');
  sim.note('reinstall', `Fresh es01 formed on ${from}; es01-es-master-1 elected master`, 'elasticsearch', 'es01');
  const kbName = kibanaPodName(runId, 9);
  sim.kibana().pods = [{ ...kbPod(kbName, from, 'k3d-eck-helm-agent-1', sim.iso()), lifecycle: 'starting', ready: false }];
  sim.stepEnd('reinstall', 'ok', { detail: `es01 green on ${from}, empty` });
  sim.wait(4);

  sim.stepStart('restore', { title: 'Restore the pre-upgrade snapshot', actor: 'elasticsearch', target: 'es01', command: 'make helm-restore' });
  sim.note('restore', 'Registered the existing minio-s3 repository on the new cluster', 'elasticsearch', 'minio');
  sim.wait(4);
  sim.note('restore', `Restoring pre-major-${runId} (27 indices)`, 'minio', 'es01');
  if (es.cluster) Object.assign(es.cluster, { initializingShards: 18, activeShards: 12, activeShardsPercent: 40 });
  es.health = 'red';
  const kbp = sim.kibana().pods[0];
  kbp.lifecycle = 'running';
  kbp.ready = true;
  sim.kibana().health = 'green';
  sim.kibana().statusVersion = from;
  sim.wait(10);
  es.health = 'yellow';
  if (es.cluster) Object.assign(es.cluster, { initializingShards: 4, activeShards: 26, activeShardsPercent: 86.7 });
  for (const n of es.nodeSets[1].nodes) n.shards = 8;
  sim.wait(6);
  es.health = 'green';
  es.docs = snapDocs;
  if (es.cluster) Object.assign(es.cluster, { initializingShards: 0, activeShards: 30, activeShardsPercent: 100 });
  sim.stepEnd('restore', 'ok', { detail: `${snapDocs.toLocaleString('en-US')} documents restored; writes after the snapshot are not in it` });
  sim.wait(2);

  sim.stepStart('roll-kibana');
  sim.wait(1);
  sim.stepEnd('roll-kibana', 'skipped', { detail: `Kibana was reinstalled on ${from} instead` });
  sim.wait(1);
  verifyStep(sim, 'make helm-verify', `All nodes on ${from}; document count matches the snapshot`, 10);

  sim.stepStart('app-start', { title: 'Restart the search app', actor: 'helm', target: 'search-demo', command: 'make helm-app-start' });
  sim.state.app!.desiredReplicas = 1;
  sim.wait(6);
  sim.state.app!.readyReplicas = 1;
  sim.state.app!.trafficMode = 'peak';
  sim.stepEnd('app-start', 'ok', { detail: 'search-demo 1/1 ready' });
  sim.traffic(3);
  sim.wait(3);
  sim.runEnd('rolled-back', `Reinstalled on ${from} and restored the snapshot`);
  sim.traffic(5);
  sim.wait(5);
  return finish(sim);
}

// ---------------------------------------------------------------------------
// Helm: Kibana-only failure, recovered with helm rollback

export function helmKibanaFail(): Replay {
  const version = '8.19.26';
  const runId = '20261219-200000';
  const sim = new Sim({
    id: 'helm-kibana-fail-rollback',
    title: 'Helm: Kibana-only failure, recovered with helm rollback',
    flow: 'helm',
    kind: 'scenario',
    scenario: 'kibana-fail',
    from: version,
    to: version,
    recordedAt: '2026-12-19T20:00:00Z',
    runId,
    initial: helmInitial(version, '2026-12-19T19:30:00Z', '2026-12-19T19:40:00Z', 2),
    seed: 53,
  });
  const plan: PlanStep[] = [
    { id: 'preflight', title: 'Run preflight', actor: 'make', target: 'es01', explain: 'Checks cluster health before changing anything.' },
    { id: 'helm-upgrade', title: 'Apply new Kibana configuration', actor: 'helm', target: 'kb01', explain: 'helm upgrade with a changed Kibana config in the values. This scenario injects an invalid kibana.yml setting. Elasticsearch is not changed.' },
    { id: 'operator-reconcile', title: 'Operator updates the Kibana Deployment', actor: 'eck-operator', target: 'kb01', explain: 'The operator renders the new Kibana configuration into the Deployment. With no version change it keeps the RollingUpdate strategy, so the old Pod keeps serving until a new one is ready.' },
    { id: 'roll-kibana', title: 'Roll out Kibana', actor: 'kubernetes', target: 'kb01', explain: 'The Deployment controller starts a new Kibana Pod with the new configuration and only removes the old Pod once the new one is ready.' },
    { id: 'verify', title: 'Verify Kibana status', actor: 'make', target: 'kb01', explain: 'Checks Kibana /api/status and that Elasticsearch stayed green.' },
  ];
  sim.runStart(plan);
  sim.wait(1);
  sim.stepStart('preflight', { command: 'make helm-scenario-kibana-fail' });
  sim.traffic(5);
  sim.wait(5);
  sim.stepEnd('preflight', 'ok', { detail: 'es01 green, kb01 available' });
  sim.wait(1);

  sim.stepStart('helm-upgrade', { command: `helm upgrade eck-stack ${HELM_CHART} -f helm/values/scenario-kibana-bad.yaml` });
  helmRelease(sim, 3, 'pending-upgrade', 'Preparing upgrade');
  sim.traffic(3);
  sim.wait(3);
  helmRelease(sim, 3, 'deployed', 'Upgrade complete');
  sim.note('helm-upgrade', 'Applied Kibana kb01 with a changed config; Elasticsearch unchanged', 'kubernetes', 'kb01');
  sim.stepEnd('helm-upgrade', 'ok', { detail: 'Release eck-stack revision 3 deployed' });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('operator-reconcile');
  sim.traffic(3);
  sim.wait(3);
  sim.note('operator-reconcile', 'Updated Deployment kb01-kb (RollingUpdate, no version change)', 'eck-operator', 'kb01');
  sim.stepEnd('operator-reconcile', 'ok', { detail: 'New ReplicaSet for kb01-kb' });
  sim.wait(1);

  sim.stepStart('roll-kibana');
  const kb = sim.kibana();
  const badName = kibanaPodName(runId, 2);
  const badPod = { ...kbPod(badName, version, 'k3d-eck-helm-agent-2', ''), lifecycle: 'pending' as const, phase: 'Pending' as const, ready: false, startedAt: null };
  kb.pods.push(badPod);
  sim.k8s('Normal', 'ScalingReplicaSet', 'deployment/kb01-kb', `Scaled up replica set ${badName.replace(/-[^-]+$/, '')} to 1`, 'deployment-controller');
  sim.traffic(3);
  sim.wait(3);
  const bp = kb.pods[1];
  bp.lifecycle = 'starting';
  bp.phase = 'Running';
  bp.startedAt = sim.iso();
  sim.k8s('Normal', 'Started', `pod/${badName}`, 'Started container kibana', 'kubelet');
  sim.traffic(8);
  sim.wait(8);
  bp.lifecycle = 'crashloop';
  bp.restarts = 3;
  bp.reason = 'CrashLoopBackOff';
  kb.health = 'yellow';
  sim.note('roll-kibana', `${badName} exits on startup: invalid setting in kibana.yml`, 'kibana', badName);
  sim.note('roll-kibana', `Old Pod ${kb.pods[0].name} keeps serving: RollingUpdate waits for the new Pod to be ready`, 'kubernetes', kb.pods[0].name);
  sim.k8s('Warning', 'BackOff', `pod/${badName}`, 'Back-off restarting failed container kibana', 'kubelet');
  sim.traffic(14);
  sim.wait(14);
  sim.stepEnd('roll-kibana', 'failed', { detail: `${badName} in CrashLoopBackOff; the previous Kibana Pod is still serving` });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('helm-rollback', { title: 'Roll back the eck-stack release', actor: 'helm', target: 'kb01', command: 'helm rollback eck-stack 2 -n elastic-stack', detail: 'Config-only failure: Elasticsearch untouched, Kibana data unchanged' });
  sim.traffic(3);
  sim.wait(3);
  helmRelease(sim, 3, 'superseded', 'Upgrade complete');
  helmRelease(sim, 4, 'deployed', 'Rollback to 2');
  sim.note('helm-rollback', 'Kibana kb01 config reverted (revision 4 = revision 2)', 'kubernetes', 'kb01');
  sim.wait(2);
  bp.lifecycle = 'terminating';
  sim.k8s('Normal', 'ScalingReplicaSet', 'deployment/kb01-kb', `Scaled down replica set ${badName.replace(/-[^-]+$/, '')} to 0`, 'deployment-controller');
  sim.traffic(4);
  sim.wait(4);
  kb.pods = kb.pods.slice(0, 1);
  kb.health = 'green';
  sim.note('helm-rollback', `${badName} removed; kb01 back to its previous configuration`, 'kubernetes', 'kb01');
  sim.stepEnd('helm-rollback', 'ok', { detail: 'Release eck-stack revision 4 deployed (rollback to 2)' });
  sim.traffic(2);
  sim.wait(2);

  sim.stepStart('verify', { command: 'make helm-verify-kibana' });
  sim.traffic(6);
  sim.wait(6);
  sim.stepEnd('verify', 'ok', { detail: 'Kibana status available; es01 green the whole time' });
  sim.wait(1);
  sim.runEnd('rolled-back', 'Recovered with helm rollback');
  sim.traffic(5);
  sim.wait(5);
  return finish(sim);
}

export const SCENARIOS: (() => Replay)[] = [gitopsPatch, helmPatchAppStopped, helmMajorLive, helmBadTag, helmRestore, helmKibanaFail];
