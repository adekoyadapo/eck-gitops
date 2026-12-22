import { describe, expect, it } from 'vitest';
import type { EsNode, FlowState, RunState } from '../contract.ts';
import {
  appLimitPct,
  componentActions,
  diffStates,
  focusActor,
  kibanaPhrase,
  narrate,
  nodeProgress,
  nodeSlots,
  podVisual,
  readApp,
  readSnapshot,
  toGerund,
  trafficWindow,
  VISUAL_LABEL,
} from './derive.ts';
import { emptyState } from './parse.ts';
import { upgradeOrder, PRODUCTION_TOPOLOGY } from './topology.ts';
import { conditionTone, kibanaExpectation, kibanaWaitingOnEs, NO_WAIT_TEXT, stepExplain, waitReasons } from './explain.ts';
import { readOptions } from './options.ts';
import type { AppState } from '../contract.ts';

function node(name: string, version: string, extra: Partial<EsNode> = {}): EsNode {
  return {
    name, phase: 'Running', ready: true, lifecycle: 'running', image: `es:${version}`, version, restarts: 0,
    k8sNode: 'n', startedAt: '2026-12-19T09:00:00Z', roles: ['data'], joined: true, esVersion: version, isElectedMaster: false, ...extra,
  };
}

function stateWith(nodes: EsNode[], spec = '8.19.26'): FlowState {
  const s = emptyState();
  s.elasticsearch = [{
    name: 'es01', namespace: 'elastic-stack', specVersion: spec, statusVersion: '8.19.5', phase: 'ApplyingChanges', health: 'yellow',
    availableNodes: nodes.length, conditions: [], upgradeInProgress: [],
    nodeSets: [{ name: 'data', roles: ['data'], desiredCount: 3, statefulSet: 'es01-es-data', nodes }],
  }];
  s.app = { name: 'search-demo', namespace: 'search-demo', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'offpeak' };
  return s;
}

const run: RunState = {
  id: 'r', flow: 'helm', kind: 'patch', title: 'Upgrade', from: '8.19.5', to: '8.19.26', status: 'running',
  startedAt: '2026-12-19T10:00:00Z', endedAt: null, currentStep: 'roll',
  steps: [{ id: 'roll', title: 'Roll es01 nodes', actor: 'eck-operator', target: 'es01', status: 'running', startedAt: '2026-12-19T10:01:00Z', endedAt: null, notes: [{ ts: '2026-12-19T10:02:00Z', detail: 'deleting es01-es-data-2', actor: 'eck-operator', target: 'es01-es-data-2' }] }],
};

describe('node display', () => {
  it('counts a node only when ready, joined and reporting the run target', () => {
    const s = stateWith([
      node('es01-es-data-0', '8.19.5'),
      node('es01-es-data-1', '8.19.26'),
      node('es01-es-data-2', '8.19.26', { lifecycle: 'starting', ready: false }),
    ]);
    expect(nodeProgress(s.elasticsearch[0], run)).toEqual({ done: 1, total: 3, version: '8.19.26', kind: 'on target' });
  });

  it('does not count a Pod that only carries the new image', () => {
    const s = stateWith([
      node('es01-es-data-0', '8.19.26', { joined: false, esVersion: null }),
      node('es01-es-data-1', '8.19.26', { esVersion: '8.19.5' }),
      node('es01-es-data-2', '8.19.26', { lifecycle: 'image-error', ready: false, joined: false, esVersion: null, reason: 'ImagePullBackOff' }),
    ]);
    expect(nodeProgress(s.elasticsearch[0], run).done).toBe(0);
    // Counted against the run's target, not spec.version.
    expect(nodeProgress(stateWith([node('a', '8.19.26')], '9.4.10').elasticsearch[0], run).done).toBe(1);
  });

  it('labels progress as ready for a bootstrap and restored for a rollback', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.5', { joined: false })]);
    expect(nodeProgress(s.elasticsearch[0], { ...run, kind: 'bootstrap', to: undefined })).toMatchObject({ done: 1, kind: 'ready', version: null });
    expect(nodeProgress(s.elasticsearch[0], { ...run, kind: 'rollback', to: '8.19.5' })).toMatchObject({ done: 1, kind: 'restored', version: '8.19.5' });
    const back: RunState = { ...run, steps: [...run.steps, { id: 'helm-rollback', title: 'helm rollback eck-stack', actor: 'helm', status: 'ok', startedAt: 'x', endedAt: 'y', notes: [] }] };
    expect(nodeProgress(s.elasticsearch[0], back)).toMatchObject({ kind: 'restored', version: '8.19.5' });
    const applied: RunState = { ...run, steps: [...run.steps, { id: 'kubectl-rollback', title: 'kubectl apply the previous manifests', actor: 'kubectl', status: 'ok', startedAt: 'x', endedAt: 'y', notes: [] }] };
    expect(nodeProgress(s.elasticsearch[0], applied)).toMatchObject({ kind: 'restored', version: '8.19.5' });
    expect(nodeProgress(s.elasticsearch[0], { ...back, kind: 'scenario', scenario: 'kibana-fail', to: '8.19.5' }))
      .toMatchObject({ done: 1, kind: 'ready', version: '8.19.5' });
  });

  it('draws a node as rejoined only once it reports the target', () => {
    expect(podVisual(node('a', '8.19.26', { startedAt: '2026-12-19T10:05:00Z' }), run)).toBe('rejoined');
    const reinstall: RunState = { ...run, steps: [...run.steps, { id: 'stack-install', title: 'Reinstall', actor: 'helm', status: 'ok', startedAt: 'x', endedAt: 'y', notes: [] }] };
    expect(podVisual(node('a', '8.19.5', { startedAt: '2026-12-19T10:05:00Z' }), reinstall)).toBe('ready');
    expect(podVisual(node('a', '8.19.26', { startedAt: '2026-12-19T10:05:00Z', esVersion: '8.19.5' }), run)).toBe('running');
    expect(podVisual(node('a', '8.19.5'), run)).toBe('running');
    expect(podVisual(node('a', '8.19.26', { joined: false }), run)).toBe('unjoined');
    expect(podVisual(node('a', '8.19.26', { lifecycle: 'image-error', ready: false, joined: false }), run)).toBe('image-error');
    expect(podVisual(null, run)).toBe('absent');
    // A missing Pod is unknown, not "being recreated".
    expect(VISUAL_LABEL.absent).toBe('No Pod');
  });

  it('keeps a slot for a Pod that is being recreated', () => {
    const slots = nodeSlots({ name: 'data', roles: [], desiredCount: 3, statefulSet: 'es01-es-data', nodes: [node('es01-es-data-0', 'x'), node('es01-es-data-2', 'x')] });
    expect(slots.map((s) => [s.name, s.node ? 'pod' : 'gap'])).toEqual([['es01-es-data-0', 'pod'], ['es01-es-data-1', 'gap'], ['es01-es-data-2', 'pod']]);
  });

  it('calls a restarted Kibana Pod ready, not rejoined', () => {
    const { joined: _joined, ...pod } = node('kb01-kb-a', '8.19.26', { startedAt: '2026-12-19T10:05:00Z' });
    expect(podVisual(pod, run)).toBe('ready');
    expect(VISUAL_LABEL.ready).toBe('Ready');
  });

  it('calls an Elasticsearch node ready on its first join during bootstrap', () => {
    const first = node('a', '8.19.26', { startedAt: '2026-12-19T10:05:00Z' });
    expect(podVisual(first, { ...run, kind: 'bootstrap' })).toBe('ready');
    expect(podVisual({ ...first, joined: false }, { ...run, kind: 'bootstrap' })).toBe('unjoined');
  });
});

describe('plain-language line', () => {
  it('describes the node that is moving and the app', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.5'), node('es01-es-data-2', '8.19.26', { lifecycle: 'pulling', ready: false })]);
    const n = narrate(s, run, 'replay');
    expect(n.text).toContain('es01-es-data-2 is pulling the 8.19.26 image');
    expect(n.text).toContain('0 of 3 nodes on 8.19.26');
    expect(n.text).toContain('serving traffic');
  });
  it('says when nothing is running', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.26')]);
    expect(narrate(s, null, 'live').text).toContain('No run is in progress');
  });
  it('does not call an app with no ready replicas "seeing errors"', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.26')]);
    s.app = { name: 'a', namespace: 'n', desiredReplicas: 1, readyReplicas: 0, trafficMode: 'peak' };
    const text = narrate(s, run, 'replay').text;
    expect(text).toContain('no ready replicas');
    expect(text).not.toContain('error');
  });
  it('names the failed step and its detail, and suggests nothing', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.26')]);
    const failed: RunState = {
      ...run,
      status: 'failed',
      currentStep: null,
      steps: [
        { id: 'images', title: 'Image check finds the missing tag', actor: 'make', status: 'failed', expect: 'failed', startedAt: 'a', endedAt: 'b', notes: [] },
        { ...run.steps[0], status: 'failed', detail: 'Elasticsearch es01 green: 6 nodes on 8.19.26', notes: [] },
      ],
    };
    const text = narrate(s, failed, 'replay').text;
    expect(text).toBe('Failed at "Roll es01 nodes": Elasticsearch es01 green: 6 nodes on 8.19.26');
    expect(text).not.toMatch(/roll ?back/i);
  });
  it('says a finished bootstrap counted nodes ready, not upgraded', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.5'), node('es01-es-data-2', '8.19.5')]);
    const text = narrate(s, { ...run, kind: 'bootstrap', to: undefined, status: 'ok', currentStep: null }, 'replay').text;
    expect(text).toContain('Bootstrap finished. 3 of 3 nodes ready.');
  });
  it('turns imperative titles into what is happening', () => {
    expect(toGerund('Take pre-upgrade snapshot')).toBe('Taking pre-upgrade snapshot');
    expect(toGerund('Roll back the release')).toBe('Rolling back the release');
    expect(toGerund('Frobnicate')).toBe('Frobnicate');
  });
});

describe('readings', () => {
  const app = (totals: Record<string, number>, extra: Partial<AppState> = {}): AppState => ({
    name: 'a', namespace: 'n', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'peak', stats: { totals, latency_ms: { p95: 9.6 } }, ...extra,
  });
  it('app: stopped, not ready, serving', () => {
    expect(readApp(null).status).toBe('unavailable');
    expect(readApp(app({ ok: 1 }, { desiredReplicas: 0, readyReplicas: 0 })).status).toBe('stopped');
    expect(readApp(app({ ok: 1 }, { readyReplicas: 0 }))).toMatchObject({ status: 'unready', label: 'Not ready' });
    expect(readApp(app({ ok: 1000 })).detail).toContain('p95 10 ms');
  });
  it('app: rates come from the change in ok + retried-ok + failed over the window', () => {
    const w = trafficWindow({ at: 0, app: app({ ok: 1000, 'retried-ok': 10, failed: 5 }) }, { at: 10_000, app: app({ ok: 1880, 'retried-ok': 15, failed: 10 }) });
    expect(w).toMatchObject({ seconds: 10 });
    expect(w!.rate).toBeCloseTo(89, 5);
    expect(w!.errPct).toBeCloseTo((5 / 890) * 100, 5);
    // Cumulative totals alone give no rate.
    expect(readApp(app({ ok: 90, failed: 10 })).rate).toBeNull();
    // A counter reset says nothing about the window.
    expect(trafficWindow({ at: 0, app: app({ ok: 5000 }) }, { at: 10_000, app: app({ ok: 20 }) })).toBeNull();
  });
  it('app: degraded follows the run\'s configured limit, not a fixed 1%', () => {
    const prev = { at: 0, app: app({ ok: 1000, failed: 0 }) };
    const cur = app({ ok: 1970, failed: 30 });
    expect(readApp(cur, prev, 10_000, 1).status).toBe('degraded');
    expect(readApp(cur, prev, 10_000, 5).status).toBe('serving');
    expect(readApp(cur, prev, 10_000, null).status).toBe('errors');
    const limitRun: RunState = { ...run, steps: [{ ...run.steps[0], id: 'traffic-report', title: 'Report the app error rate (limit 2.5%)' }] };
    expect(appLimitPct(limitRun)).toBe(2.5);
    expect(appLimitPct({ ...run, steps: [{ ...run.steps[0], detail: '0 failed, 0 succeeded after a retry, of 5418 (limit 1%)' }] })).toBe(1);
    expect(appLimitPct(run)).toBeNull();
  });
  it('snapshot: protected by a snapshot from this run', () => {
    const s = emptyState();
    s.snapshots = { repository: 'minio-s3', count: 1, latest: { name: 'pre', state: 'SUCCESS', startTime: '2026-12-19T10:00:30Z', endTime: '2026-12-19T10:00:40Z', indices: 3 } };
    const r = readSnapshot(s, run, Date.parse('2026-12-19T10:03:40Z'));
    expect(r).toMatchObject({ label: 'Protected', tone: 'ok', protectedNow: true });
    expect(r.detail).toContain('3 min ago');
    s.snapshots = null;
    expect(readSnapshot(s, run, 0).label).toBe('No data');
  });
});

describe('histories', () => {
  it('records what changed on each component between two states', () => {
    const a = stateWith([node('es01-es-data-2', '8.19.5')]);
    const b = stateWith([node('es01-es-data-2', '8.19.26', { lifecycle: 'pulling', ready: false, joined: false })]);
    const labels = diffStates(a, b, 't').map((x) => `${x.component}|${x.label}`);
    expect(labels).toContain('pod:es01-es-data-2|Pulling image 8.19.26');
    expect(labels).toContain('pod:es01-es-data-2|Left the cluster');
  });

  it('lists step notes aimed at a node, scoped to the run, without marking finished events current', () => {
    const observed = [
      { ts: '2026-12-19T09:00:00Z', component: 'pod:es01-es-data-2', label: 'From an earlier run', tone: 'info' as const },
      { ts: '2026-12-19T10:03:00Z', component: 'pod:es01-es-data-2', label: 'Pulling image 8.19.26', tone: 'info' as const },
      { ts: '2026-12-19T10:03:00Z', component: 'pod:es01-es-data-2', label: 'Pulling image 8.19.26', tone: 'info' as const },
    ];
    const acts = componentActions({ id: 'pod:es01-es-data-2', targets: ['es01-es-data-2'] }, run, observed);
    expect(acts.map((a) => a.label)).toEqual(['deleting es01-es-data-2', 'Pulling image 8.19.26']);
    expect(acts.every((a) => !a.current)).toBe(true);
  });
  it('marks a running step as current only while the run is going', () => {
    const acts = componentActions({ id: 'es:es01', targets: ['es01'] }, run, []);
    expect(acts.find((a) => a.source === 'step')?.current).toBe(true);
    const done = componentActions({ id: 'es:es01', targets: ['es01'] }, { ...run, status: 'failed' }, []);
    expect(done.some((a) => a.current)).toBe(false);
  });

  it('follows the request from actor to actor', () => {
    const events = [
      { v: 1 as const, ts: 'a', flow: 'helm' as const, run_id: 'r', type: 'step.start' as const, step: 'roll', actor: 'helm' as const },
      { v: 1 as const, ts: 'b', flow: 'helm' as const, run_id: 'r', type: 'note' as const, step: 'roll', actor: 'eck-operator' as const, detail: 'x' },
    ];
    expect(focusActor(run, events)).toMatchObject({ actor: 'eck-operator', from: 'helm' });
    expect(focusActor({ ...run, status: 'ok' }, events)).toBeNull();
  });
});

describe('upgrade order', () => {
  it('follows ECK: data before masters, highest ordinal first', () => {
    const order = upgradeOrder([
      { name: 'master', roles: ['master'], count: 3, statefulSet: 'es01-es-master' },
      { name: 'data', roles: ['data', 'ingest'], count: 3, statefulSet: 'es01-es-data' },
    ]);
    expect(order.map((o) => o.name)).toEqual(['es01-es-data-2', 'es01-es-data-1', 'es01-es-data-0', 'es01-es-master-2', 'es01-es-master-1', 'es01-es-master-0']);
  });
  it('orders data tiers warm before hot', () => {
    const order = upgradeOrder(PRODUCTION_TOPOLOGY);
    expect(order.map((o) => o.set)).toEqual(['warm', 'warm', 'hot', 'hot', 'hot', 'master', 'master', 'master']);
  });
  it('treats mixed master+data nodes as masters', () => {
    const order = upgradeOrder([{ name: 'default', roles: ['master', 'data'], count: 3, statefulSet: 'es01-es-default' }]);
    expect(order.map((o) => o.name)).toEqual(['es01-es-default-2', 'es01-es-default-1', 'es01-es-default-0']);
    expect(order.every((o) => o.isMaster)).toBe(true);
  });
});

describe('recovery and waiting', () => {
  it('leads with the recovery step after a failure', () => {
    const s = stateWith([node('es01-es-data-2', '8.19.99', { lifecycle: 'image-error', ready: false, joined: false, reason: 'ImagePullBackOff' })], '8.19.99');
    const failedRun: RunState = {
      ...run,
      currentStep: 'helm-rollback',
      steps: [
        { ...run.steps[0], status: 'failed', endedAt: '2026-12-19T10:03:00Z', notes: [] },
        { id: 'helm-rollback', title: 'Roll back the eck-stack release', actor: 'helm', status: 'running', startedAt: '2026-12-19T10:04:00Z', endedAt: null, notes: [] },
      ],
    };
    const n = narrate(s, failedRun, 'replay');
    expect(n.text).toMatch(/^Helm: Rolling back the eck-stack release, after "Roll es01 nodes" failed\./);
    expect(n.tone).toBe('warn');
  });

  it('lists every queue entry with its own status, message and exact predicate', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.5'), node('es01-es-data-2', '8.19.26', { lifecycle: 'starting', ready: false, joined: false })]);
    s.elasticsearch[0].upgradeInProgress = [
      { name: 'es01-es-data-2', status: 'DELETED', message: 'Deleting pod for rolling upgrade' },
      { name: 'es01-es-data-1', status: 'PENDING', predicate: 'do_not_restart_healthy_node_if_MaxUnavailable_reached' },
      { name: 'es01-es-data-0', status: 'PENDING', predicate: 'require_started_replica', message: 'shard x has no started replica' },
      { name: 'es01-es-master-2', status: 'PENDING' },
    ];
    const q = waitReasons(s, run).filter((w) => w.kind === 'queue');
    expect(q.map((w) => [w.text, w.status, w.predicate, w.detail])).toEqual([
      ['es01-es-data-2', 'DELETED', undefined, 'Deleting pod for rolling upgrade'],
      ['es01-es-data-1', 'PENDING', 'do_not_restart_healthy_node_if_MaxUnavailable_reached', undefined],
      ['es01-es-data-0', 'PENDING', 'require_started_replica', 'shard x has no started replica'],
      ['es01-es-master-2', 'PENDING', undefined, undefined],
    ]);
  });

  it('reports no wait for an empty queue, never "matches its spec"', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.26')]);
    expect(waitReasons(s, null)).toEqual([]);
    expect(NO_WAIT_TEXT).toBe('No wait reported');
  });

  it('says Kibana waits on Elasticsearch only when ECK reported the delay', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.26')]);
    s.elasticsearch[0].statusVersion = '8.19.26';
    s.kibana = { name: 'kb01', namespace: 'n', specVersion: '9.4.10', statusVersion: '8.19.26', health: 'green', pods: [] };
    expect(kibanaWaitingOnEs(s, run)).toBeNull();
    expect(waitReasons(s, run).some((w) => w.kind === 'kibana')).toBe(false);
    // The expectation is worded as one, from the versions.
    expect(kibanaExpectation(s, run)).toMatch(/^Expected: ECK holds Kibana 9.4.10 while es01 reports 8.19.26/);
    s.events = [{ ts: '2026-12-19T10:02:00Z', type: 'Warning', reason: 'Delayed', object: 'kibana/kb01', message: 'Delaying deployment of version 9.4.10 since the referenced elasticsearch is not upgraded yet', source: 'kibana-controller' }];
    expect(kibanaWaitingOnEs(s, run)?.message).toContain('Delaying deployment');
    expect(waitReasons(s, run).find((w) => w.kind === 'kibana')?.text).toBe('Kibana kb01 waits on Elasticsearch');
  });

  it('expects a patch Kibana change to go ahead while Elasticsearch rolls', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5')]);
    s.kibana = { name: 'kb01', namespace: 'n', specVersion: '8.19.26', statusVersion: '8.19.5', health: 'green', pods: [] };
    expect(kibanaExpectation(s, run)).toContain('differ only in the patch version');
    expect(kibanaPhrase(s.kibana)).toBe('No Kibana Pod is reported for kb01');
    expect(kibanaPhrase(s.kibana)).not.toContain('recreated');
  });

  it('explains a step only with the plan\'s own text', () => {
    expect(stepExplain({ explain: undefined })).toBeNull();
    expect(stepExplain({ explain: 'given' })).toBe('given');
  });

  it('treats ResourcesAwareManagement=False as benign and an empty list as no data', () => {
    expect(conditionTone('ResourcesAwareManagement', 'False')).toBe('neutral');
    expect(conditionTone('ElasticsearchIsReachable', 'False')).toBe('warn');
    expect(conditionTone('RunningDesiredVersion', 'True')).toBe('ok');
  });
});

describe('upgrade order wording', () => {
  it('words the order as an expectation and never puts the elected master last', () => {
    const order = upgradeOrder([{ name: 'master', roles: ['master'], count: 3, statefulSet: 'es01-es-master' }]);
    for (const o of order) {
      expect(o.reason).toMatch(/expected/);
      expect(o.reason).not.toMatch(/elected|last/);
    }
  });
});

describe('url options', () => {
  it('reads mode, replay, time and flags', () => {
    expect(readOptions('?mode=replay&replay=a&t=1:30&paused=1&speed=8&hover=pod:x&flyout=1')).toMatchObject({ mode: 'replay', replay: 'a', t: 90_000, paused: true, speed: 8, hover: 'pod:x', flyout: true });
    expect(readOptions('?mode=bogus&t=-4&speed=0')).toMatchObject({ mode: undefined, t: undefined, speed: undefined, paused: false });
  });
});
