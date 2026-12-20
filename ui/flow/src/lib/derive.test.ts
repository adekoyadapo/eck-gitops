import { describe, expect, it } from 'vitest';
import type { EsNode, FlowState, RunState } from '../contract.ts';
import {
  componentActions,
  diffStates,
  focusActor,
  narrate,
  nodeProgress,
  nodeSlots,
  podVisual,
  readApp,
  readSnapshot,
  toGerund,
} from './derive.ts';
import { emptyState } from './parse.ts';
import { upgradeOrder, PRODUCTION_TOPOLOGY } from './topology.ts';
import { explainStep, operatorWaitingOn } from './explain.ts';
import { readOptions } from './options.ts';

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
  it('counts nodes on the desired version, ready and running', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.26'), node('es01-es-data-2', '8.19.26', { lifecycle: 'starting', ready: false })]);
    expect(nodeProgress(s.elasticsearch[0], run)).toEqual({ done: 1, total: 3, version: '8.19.26', isTarget: true });
  });

  it('marks nodes replaced during the run as rejoined', () => {
    expect(podVisual(node('a', '8.19.26', { startedAt: '2026-12-19T10:05:00Z' }), run)).toBe('rejoined');
    expect(podVisual(node('a', '8.19.5'), run)).toBe('running');
    expect(podVisual(node('a', '8.19.26', { joined: false }), run)).toBe('starting');
    expect(podVisual(null, run)).toBe('absent');
  });

  it('keeps a slot for a Pod that is being recreated', () => {
    const slots = nodeSlots({ name: 'data', roles: [], desiredCount: 3, statefulSet: 'es01-es-data', nodes: [node('es01-es-data-0', 'x'), node('es01-es-data-2', 'x')] });
    expect(slots.map((s) => [s.name, s.node ? 'pod' : 'gap'])).toEqual([['es01-es-data-0', 'pod'], ['es01-es-data-1', 'gap'], ['es01-es-data-2', 'pod']]);
  });
});

describe('plain-language line', () => {
  it('describes the node that is moving and the app', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.5'), node('es01-es-data-2', '8.19.26', { lifecycle: 'pulling', ready: false })]);
    const n = narrate(s, run, 'replay');
    expect(n.text).toContain('es01-es-data-2 is pulling the 8.19.26 image');
    expect(n.text).toContain('0 of 3 nodes on 8.19.26');
    expect(n.text).toContain('still being served');
  });
  it('says when nothing is running', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.26')]);
    expect(narrate(s, null, 'live').text).toContain('No upgrade is running');
  });
  it('turns imperative titles into what is happening', () => {
    expect(toGerund('Take pre-upgrade snapshot')).toBe('Taking pre-upgrade snapshot');
    expect(toGerund('Roll back the release')).toBe('Rolling back the release');
    expect(toGerund('Frobnicate')).toBe('Frobnicate');
  });
});

describe('readings', () => {
  it('app: serving, stopped, degraded', () => {
    expect(readApp(null).status).toBe('unavailable');
    expect(readApp({ name: 'a', namespace: 'n', desiredReplicas: 0, readyReplicas: 0, trafficMode: null }).status).toBe('stopped');
    expect(readApp({ name: 'a', namespace: 'n', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'peak', stats: { totals: { ok: 90, failed: 10 } } }).status).toBe('degraded');
    expect(readApp({ name: 'a', namespace: 'n', desiredReplicas: 1, readyReplicas: 1, trafficMode: 'peak', stats: { totals: { ok: 1000, failed: 0 }, latency_ms: { p95: 9.6 } } }).detail).toContain('p95 10 ms');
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

  it('lists step notes aimed at a node and marks the newest as current', () => {
    const acts = componentActions({ id: 'pod:es01-es-data-2', targets: ['es01-es-data-2'] }, run, [{ ts: '2026-12-19T10:03:00Z', component: 'pod:es01-es-data-2', label: 'Pulling image 8.19.26', tone: 'info' }]);
    expect(acts.map((a) => a.label)).toEqual(['deleting es01-es-data-2', 'Pulling image 8.19.26']);
    expect(acts.map((a) => a.current)).toEqual([false, true]);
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

  it('says what the operator waits on, with the predicate holding the queue', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5'), node('es01-es-data-1', '8.19.5'), node('es01-es-data-2', '8.19.26', { lifecycle: 'starting', ready: false, joined: false })]);
    s.elasticsearch[0].upgradeInProgress = [
      { name: 'es01-es-data-2', status: 'DELETED', message: 'Deleting pod for rolling upgrade' },
      { name: 'es01-es-data-1', status: 'PENDING', predicate: 'do_not_restart_healthy_node_if_MaxUnavailable_reached' },
    ];
    const w = operatorWaitingOn(s, run);
    expect(w[0]).toMatchObject({ text: 'es01-es-data-2 to rejoin the cluster', detail: 'status: Deleting pod for rolling upgrade' });
    expect(w[1].text).toBe('1 more node queued (data-1)');
    expect(w[1].detail).toContain('If maxUnavailable is reached, only unhealthy Pods may be deleted.');
  });

  it('explains Kibana waiting for Elasticsearch', () => {
    const s = stateWith([node('es01-es-data-0', '8.19.5')]);
    s.kibana = { name: 'kb01', namespace: 'n', specVersion: '8.19.26', statusVersion: '8.19.5', health: 'green', pods: [] };
    expect(operatorWaitingOn(s, run).map((x) => x.text)).toContain('Kibana kb01 waits for Elasticsearch to finish upgrading before it moves to 8.19.26');
  });

  it('falls back to a sourced explanation for unplanned steps', () => {
    expect(explainStep({ id: 'helm-rollback', title: 'Roll back', explain: undefined })).toContain('downgrading a node is not supported');
    expect(explainStep({ id: 'x', title: 'y', explain: 'given' })).toBe('given');
  });
});

describe('url options', () => {
  it('reads mode, replay, time and flags', () => {
    expect(readOptions('?mode=replay&replay=a&t=1:30&paused=1&speed=8&hover=pod:x&flyout=1')).toMatchObject({ mode: 'replay', replay: 'a', t: 90_000, paused: true, speed: 8, hover: 'pod:x', flyout: true });
    expect(readOptions('?mode=bogus&t=-4&speed=0')).toMatchObject({ mode: undefined, t: undefined, speed: undefined, paused: false });
  });
});
