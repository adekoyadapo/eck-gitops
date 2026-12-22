import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { describe, expect, it } from 'vitest';
import type { EceInstance, EceState, EceZoneState, FlowState, Replay, RunState } from '../contract.ts';
import { ActorRail } from '../components/ActorRail.tsx';
import { ClusterView } from '../components/ClusterView.tsx';
import { HoverProvider } from '../components/hover.tsx';
import { Pipeline } from '../components/Pipeline.tsx';
import { ProductionFlyout } from '../components/ProductionFlyout.tsx';
import { StoryBand } from '../components/StoryBand.tsx';
import { TechPanel } from '../components/TechPanel.tsx';
import { TopBar } from '../components/TopBar.tsx';
import { actorsForFlow, flowInfo, railActors } from './actors.ts';
import { deliveryKind, narrate, readApp, replayBadgeInfo } from './derive.ts';
import { deriveEceView, eceStepMeta, inferHopKind, parseEce, redactCredentials } from './ece.ts';
import { ECE_EXPLAIN } from './explain.ts';
import { emptyState, KNOWN_FLOWS, parseFlowState, parseReplayMeta } from './parse.ts';
import { mergeReplays, stepMarkers } from './replay.ts';
import { ViewContext, type View } from '../view.ts';

function makeInst(name: string, zone: string, version: string, extra: Partial<EceInstance> = {}): EceInstance {
  return {
    name,
    resource: 'elasticsearch',
    zone,
    allocatorId: '10.0.1.4',
    version,
    running: true,
    healthy: true,
    containerStarted: true,
    maintenanceMode: false,
    roles: ['master', 'data_hot', 'ingest'],
    memoryMb: 1024,
    ...extra,
  };
}

function makeZone(zone: string, instances: EceInstance[], allocatorIds = ['10.0.1.4']): EceZoneState {
  return {
    zone,
    allocatorIds,
    healthy: instances.every((i) => i.running && i.healthy),
    instances,
  };
}

function baseEce(overrides: Partial<EceState> = {}): EceState {
  const z1 = makeZone('zone-1', [
    makeInst('instance-0000000000', 'zone-1', '8.19.5', { isMaster: true }),
    makeInst('instance-0000000001', 'zone-1', '8.19.5', { resource: 'kibana', roles: ['kibana'] }),
  ]);
  return {
    deploymentId: '6c405b311b964ecbab6db9c46d6a7bba',
    deploymentName: 'eck-flow-demo',
    region: 'ece-region',
    status: 'started',
    healthy: true,
    degraded: false,
    error: null,
    currentVersion: '8.19.5',
    targetVersion: '8.19.23',
    previousVersion: '8.19.5',
    kibanaVersion: '8.19.5',
    kibanaTargetVersion: '8.19.23',
    hopKind: 'patch',
    phase: 'per-zone-rolling',
    planAttemptId: '9ea5cebe-ffde-4c54-9f1e-49f557f28b3e',
    planStatus: 'running',
    stayedOnPreviousVersion: false,
    failedAttempt: null,
    startedAt: '2026-12-21T21:30:00Z',
    endedAt: null,
    elapsedSeconds: 95,
    zoneCount: 1,
    zones: [z1],
    elasticsearch: {
      refId: 'main-elasticsearch',
      status: 'started',
      healthy: true,
      currentVersion: '8.19.5',
      targetVersion: '8.19.23',
      zoneCount: 1,
      instances: z1.instances.filter((i) => i.resource === 'elasticsearch'),
      masterInstance: 'instance-0000000000',
      endpoint: 'https://demo.ece.local:9243',
    },
    kibana: {
      refId: 'main-kibana',
      status: 'started',
      healthy: true,
      currentVersion: '8.19.5',
      targetVersion: '8.19.23',
      zoneCount: 1,
      instances: z1.instances.filter((i) => i.resource === 'kibana'),
    },
    steps: [
      {
        id: 'plan-validator',
        label: 'Validate deployment plan',
        known: true,
        resource: 'elasticsearch',
        actor: 'ece-api',
        phase: 'submit-plan',
        status: 'ok',
        stage: 'completed',
        startedAt: '2026-12-21T21:30:00Z',
        endedAt: '2026-12-21T21:30:02Z',
        durationMs: 2000,
      },
      {
        id: 'rolling-upgrade',
        label: 'Roll instances zone by zone',
        known: true,
        resource: 'elasticsearch',
        actor: 'elasticsearch',
        phase: 'per-zone-rolling',
        status: 'running',
        stage: 'in_progress',
        startedAt: '2026-12-21T21:30:03Z',
        endedAt: null,
        durationMs: null,
        detail: 'Upgrading zone-1 instances to 8.19.23',
      },
      {
        id: 'kibana-upgrade',
        label: 'Roll Kibana instances',
        known: true,
        resource: 'kibana',
        actor: 'kibana',
        phase: 'per-zone-rolling',
        status: 'pending',
        stage: null,
        startedAt: null,
        endedAt: null,
        durationMs: null,
      },
    ],
    history: [
      {
        attemptId: '11112222-3333-4444-5555-666677778888',
        version: '8.19.5',
        status: 'succeeded',
        healthy: true,
        startedAt: '2026-12-21T21:00:00Z',
        endedAt: '2026-12-21T21:03:00Z',
        durationMs: 180_000,
      },
    ],
    ...overrides,
  };
}

function eceFlowState(ece: EceState | null): FlowState {
  const s = emptyState();
  s.mode = 'live';
  s.flow = 'ece';
  s.detected = { gitops: false, helm: false, kubectl: false, ece: true };
  s.ece = ece;
  return s;
}

function renderWithView(state: FlowState, run: RunState | null = null, flow: string | null = state.flow): string {
  const view: View = {
    mode: 'live',
    flow,
    state,
    run,
    events: [],
    observed: [],
    now: Date.parse('2026-12-21T21:31:35Z'),
    replay: null,
    app: readApp(state.app),
    speed: 1,
  };
  return renderToStaticMarkup(
    createElement(
      ViewContext.Provider,
      { value: view },
      createElement(
        HoverProvider,
        null,
        createElement(StoryBand, { connection: 'stream', lastUpdate: view.now, wallNow: view.now }),
        createElement(Pipeline),
        createElement(ActorRail),
        createElement(ClusterView),
        createElement(TechPanel),
      ),
    ),
  );
}

describe('product rename and four-path selector', () => {
  it('lists all four flows including ECE and renders Elastic Orchestrator Flow', () => {
    expect(KNOWN_FLOWS).toEqual(['gitops', 'helm', 'kubectl', 'ece']);
    expect(flowInfo('ece')).toMatchObject({ label: 'ECE', short: 'ECE' });
    const html = renderToStaticMarkup(
      createElement(TopBar, {
        flows: KNOWN_FLOWS.map((name) => ({ name, live: name === 'ece', replays: name === 'helm' ? 7 : 0 })),
        flow: 'ece',
        onFlow: () => {},
        mode: 'live',
        liveAvailable: true,
        liveFlow: 'ece',
        onMode: () => {},
        replays: [],
        replayId: null,
        onReplay: () => {},
        onProduction: () => {},
      }),
    );
    expect(html).toContain('Elastic Orchestrator Flow');
    expect(html).not.toContain('ECK upgrade flow');
    expect(html).toContain('GitOps');
    expect(html).toContain('Helm');
    expect(html).toContain('kubectl');
    expect(html).toContain('ECE');
  });
});

describe('ECE parse and derive path', () => {
  it('parses FlowState.ece, classifies patch/minor/major hops, and derives elapsed, healthy and attempt id', () => {
    expect(inferHopKind('8.19.5', '8.19.23')).toBe('patch');
    expect(inferHopKind('8.18.2', '8.19.5')).toBe('minor');
    expect(inferHopKind('8.19.23', '9.2.8')).toBe('major');
    expect(inferHopKind('8.19.5', '8.19.5')).toBeNull();

    const parsed = parseFlowState({
      v: 1,
      generatedAt: '2026-12-21T21:31:35Z',
      mode: 'live',
      flow: 'ece',
      detected: { gitops: false, helm: false, kubectl: false, ece: true },
      ece: baseEce({ hopKind: null, currentVersion: '8.19.23', targetVersion: '9.2.8', previousVersion: '8.19.23' }),
    });

    expect(parsed.errors).toEqual([]);
    expect(parsed.flow).toBe('ece');
    expect(parsed.detected.ece).toBe(true);
    expect(deliveryKind({ flow: 'ece', state: parsed })).toBe('ece');

    const derived = deriveEceView(parsed, null, Date.parse('2026-12-21T21:31:35Z'));
    expect(derived.hopKind).toBe('major');
    expect(derived.currentVersion).toBe('8.19.23');
    expect(derived.targetVersion).toBe('9.2.8');
    expect(derived.healthy).toBe(true);
    expect(derived.planAttemptId).toBe('9ea5cebe-ffde-4c54-9f1e-49f557f28b3e');
    expect(derived.elapsedMs).toBe(95_000);
    expect(narrate(parsed, null, 'live').text).toContain('8.19.23 → 9.2.8 (major)');
  });

  it('scrubs credentials from any URL, header or detail string', () => {
    expect(redactCredentials('https://elastic:S3cr3tPass!@ece.example.com:9243/_cluster/health')).toBe(
      'https://ece.example.com:9243/_cluster/health',
    );
    expect(redactCredentials('curl -k -u admin:MyPass123 https://ece:12443/api/v1/deployments?api_key=tok999')).toBe(
      'curl -k -u [redacted] https://ece:12443/api/v1/deployments?api_key=[redacted]',
    );
    const ece = parseEce({
      ...baseEce(),
      error: 'GET https://admin:SuperSecret@10.0.0.5:12443/api/v1/deployments failed',
      elasticsearch: {
        ...baseEce().elasticsearch!,
        endpoint: 'https://elastic:LeakMeNot@es.ece.local:9243',
      },
    })!;
    expect(ece.error).not.toContain('SuperSecret');
    expect(ece.elasticsearch?.endpoint).toBe('https://es.ece.local:9243');
  });
});

describe('ECE unknown step id handling', () => {
  it('resolves known steps from ECE_STEP_TABLE and gives unknown step ids a safe fallback label with raw id in tooltip', () => {
    const known = eceStepMeta('plan-validator', 'elasticsearch');
    expect(known).toMatchObject({
      label: 'Validate deployment plan',
      rawId: 'plan-validator',
      known: true,
      actor: 'ece-api',
    });
    expect(known.tooltip).toContain('plan-validator');

    const unknown = eceStepMeta('custom-quantum-shard-fence_v2', 'elasticsearch');
    expect(unknown.known).toBe(false);
    expect(unknown.rawId).toBe('custom-quantum-shard-fence_v2');
    expect(unknown.label).toBe('Custom quantum shard fence v2');
    expect(unknown.tooltip).toContain('custom-quantum-shard-fence_v2');

    // Even when a step arrives with raw id as its label, unknown step renders fallback + raw tooltip and never disappears.
    const state = parseFlowState({
      v: 1,
      mode: 'live',
      flow: 'ece',
      detected: { ece: true },
      ece: baseEce({
        steps: [
          ...baseEce().steps,
          {
            id: 'mystery-allocator-probe',
            label: 'mystery-allocator-probe',
            known: false,
            resource: 'elasticsearch',
            actor: 'ece-api',
            phase: 'plan-steps',
            status: 'running',
            stage: 'in_progress',
            startedAt: '2026-12-21T21:31:00Z',
            endedAt: null,
            durationMs: null,
          },
        ],
      }),
    });

    const derived = deriveEceView(state, null, Date.parse('2026-12-21T21:31:35Z'));
    const step = derived.steps.find((s) => s.id === 'mystery-allocator-probe')!;
    expect(step).toBeDefined();
    expect(step.known).toBe(false);
    expect(step.label).toBe('Mystery allocator probe');
    expect(step.tooltip).toContain('mystery-allocator-probe');

    const html = renderWithView(state);
    expect(html).toContain('Mystery allocator probe');
    expect(html).toContain('mystery-allocator-probe');
  });
});

describe('ECE failed plan state', () => {
  it('surfaces the failed plan error text and "Still on previous version" state', () => {
    const state = eceFlowState(
      baseEce({
        healthy: true,
        currentVersion: '8.19.23',
        targetVersion: '8.19.23',
        previousVersion: '8.19.23',
        phase: 'failed',
        planStatus: 'failed',
        stayedOnPreviousVersion: true,
        failedAttempt: {
          attemptId: 'bad-attempt-9911',
          targetVersion: '8.19.23',
          failedStepId: 'apply-plan-settings',
          failedStepLabel: 'Apply cluster plan settings',
          error: 'unknown setting [this.setting.does.not.exist] please check that any required plugins are installed',
          startedAt: '2026-12-21T21:40:00Z',
          endedAt: '2026-12-21T21:41:12Z',
          rolledBack: false,
          stayedOnPreviousVersion: true,
          previousVersion: '8.19.23',
        },
      }),
    );

    const derived = deriveEceView(state, null, Date.parse('2026-12-21T21:42:00Z'));
    expect(derived.planStatus).toBe('failed');
    expect(derived.failedPlan).toMatchObject({
      attemptId: 'bad-attempt-9911',
      failedStepId: 'apply-plan-settings',
      failedStepLabel: 'Apply cluster plan settings',
      stayedOnPreviousVersion: true,
      liveVersion: '8.19.23',
    });
    expect(derived.failedPlan?.error).toContain('this.setting.does.not.exist');

    const n = narrate(state, null, 'live');
    expect(n.tone).toBe('bad');
    expect(n.text).toContain('this.setting.does.not.exist');
    expect(n.text).toContain('Still live on previous version 8.19.23');

    const html = renderWithView(state);
    expect(html).toContain('this.setting.does.not.exist');
    expect(html).toContain('Still on previous version (8.19.23)');
  });
});

describe('ECE 1, 2, and 3 availability zones', () => {
  for (const count of [1, 2, 3] as const) {
    it(`derives and renders ${count} availability zone${count === 1 ? '' : 's'}`, () => {
      const zones = Array.from({ length: count }, (_, idx) => {
        const zName = `zone-${idx + 1}`;
        const instances = [makeInst(`instance-000000000${idx}`, zName, '8.19.23')];
        // Simulate grow-then-shrink in zone-1 when 3 zones are present.
        if (count === 3 && idx === 0) {
          instances.push(makeInst('instance-0000000099', zName, '8.19.5', { maintenanceMode: true }));
        }
        return makeZone(zName, instances, [`10.0.1.${idx + 1}`]);
      });
      const state = eceFlowState(baseEce({ zoneCount: count, zones }));
      const derived = deriveEceView(state, null, Date.parse('2026-12-21T21:31:35Z'));
      expect(derived.zoneCount).toBe(count);
      expect(derived.zones).toHaveLength(count);
      if (count === 3) {
        expect(derived.zones[0].visual).toBe('shrinking');
      }

      const html = renderWithView(state);
      expect(html).toContain(`data-zones="${count}"`);
      for (let i = 1; i <= count; i++) {
        expect(html).toContain(`zone-${i}`);
      }
    });
  }
});

describe('ECE optional traffic panel', () => {
  it('tolerates missing optional traffic without crashing or rendering the traffic card', () => {
    const state = eceFlowState(baseEce({ traffic: undefined }));
    const derived = deriveEceView(state, null, Date.parse('2026-12-21T21:31:35Z'));
    expect(derived.traffic).toBeNull();

    const html = renderWithView(state);
    expect(html).not.toContain('ece-traffic');
    expect(html).toContain('no traffic probe reported');
  });

  it('parses and renders traffic mode (peak/offpeak), ok/err counts, and failed window when present', () => {
    const state = eceFlowState(
      baseEce({
        traffic: {
          mode: 'peak',
          readsOk: 180,
          readsErr: 2,
          writesOk: 720,
          writesErr: 3,
          failedWindows: 3,
          failedWindow: {
            firstAt: '2026-12-21T21:30:40Z',
            lastAt: '2026-12-21T21:30:42Z',
            seconds: 3,
          },
        },
      }),
    );
    const derived = deriveEceView(state, null, Date.parse('2026-12-21T21:31:35Z'));
    expect(derived.traffic).toEqual({
      mode: 'peak',
      ok: 900,
      err: 5,
      readsOk: 180,
      readsErr: 2,
      writesOk: 720,
      writesErr: 3,
      failedWindows: 3,
      failedWindowText: '21:30:40–21:30:42 (3s)',
    });

    const html = renderWithView(state);
    expect(html).toContain('ece-traffic');
    expect(html).toContain('peak');
    expect(html).toContain('900');
    expect(html).toContain('21:30:40–21:30:42 (3s)');
  });
});

describe('actor rail: no Make on ECE, Make preserved on ECK paths', () => {
  it('excludes make on ECE (even if a step carries actor=make) and keeps Engineer -> ECE API -> Allocators -> ES -> Kibana', () => {
    const state = eceFlowState(baseEce());
    expect(actorsForFlow(null, state, 'ece', 'ece')).toEqual([
      'engineer',
      'ece-api',
      'ece-allocator',
      'elasticsearch',
      'kibana',
    ]);
    expect(railActors(['make', 'ece-api', 'ece-allocator', 'elasticsearch', 'kibana'], 'ece')).not.toContain('make');

    const runWithMake: RunState = {
      id: 'ece-r1',
      flow: 'ece',
      kind: 'patch',
      title: 'ECE upgrade',
      status: 'running',
      startedAt: '2026-12-21T21:30:00Z',
      endedAt: null,
      currentStep: 's1',
      steps: [{ id: 's1', title: 'Trigger upgrade', actor: 'make', status: 'running', startedAt: '2026-12-21T21:30:00Z', endedAt: null, notes: [] }],
    };
    const eceActors = actorsForFlow(runWithMake, state, 'ece', 'ece');
    expect(eceActors).not.toContain('make');
    expect(eceActors).toEqual(['engineer', 'ece-api', 'ece-allocator', 'elasticsearch', 'kibana']);

    const eceHtml = renderWithView(state, runWithMake, 'ece');
    expect(eceHtml).toContain('Engineer → API/UI');
    expect(eceHtml).toContain('ECE API');
    expect(eceHtml).toContain('Allocators / zones');
    expect(eceHtml).not.toContain('<span class="station-label">make</span>');
  });

  it('keeps make on all three ECK paths (GitOps, Helm, kubectl)', () => {
    for (const flow of ['gitops', 'helm', 'kubectl'] as const) {
      const s = emptyState();
      s.mode = 'live';
      s.flow = flow;
      if (flow === 'gitops') {
        s.argocd = { app: 'eck-gitops', syncStatus: 'Synced', healthStatus: 'Healthy', targetRevision: 'main', revision: 'abc', operationPhase: 'Succeeded', operationMessage: null, resources: [] };
      } else if (flow === 'helm') {
        s.helm = { releases: [], history: [] };
      } else {
        s.kubectl = { dir: 'generated/kubectl/applied', current: 1, applied: [] };
      }
      const list = actorsForFlow(null, s, flow, deliveryKind({ flow, state: s }));
      expect(list, `${flow} idle rail`).toContain('make');
      expect(list[0]).toBe('engineer');
      expect(list[1]).toBe('make');

      const html = renderWithView(s, null, flow);
      expect(html).toContain('<span class="station-label">make</span>');
      expect(html).toContain('K8s events');
    }
  });
});

describe('ECE terminology and Plan events tab', () => {
  it('shows Plan events fed by the plan attempt log on ECE, hides it when empty, and contains no Kubernetes-only wording', () => {
    const state = eceFlowState(baseEce());
    const view: View = {
      mode: 'live',
      flow: 'ece',
      state,
      run: null,
      events: [],
      observed: [],
      now: Date.parse('2026-12-21T21:31:35Z'),
      replay: null,
      app: readApp(null),
      speed: 1,
    };

    const fullHtml = renderToStaticMarkup(
      createElement(
        ViewContext.Provider,
        { value: view },
        createElement(
          HoverProvider,
          null,
          createElement(StoryBand, { connection: 'stream', lastUpdate: view.now, wallNow: view.now }),
          createElement(Pipeline),
          createElement(ActorRail),
          createElement(ClusterView),
          createElement(TechPanel, { initialTab: 'events' }),
          createElement(ProductionFlyout, { onClose: () => {} }),
        ),
      ),
    );

    expect(fullHtml).toContain('Plan events');
    expect(fullHtml).toContain('elasticsearch/plan-validator');
    expect(fullHtml).toContain('elasticsearch/rolling-upgrade');
    expect(fullHtml).not.toContain('K8s events');

    // Strip HTML tags/attributes so class names like .k8s-events do not trigger visible-copy checks.
    const visibleText = fullHtml.replace(/<[^>]+>/g, ' ');
    expect(visibleText).not.toMatch(/\bk8s\b|kubernetes|\bpods?\b|\bnamespaces?\b|\bkubectl\b|\bargo\b|statefulset/i);

    // When ECE has no started plan steps and no failedAttempt, the empty events tab is hidden by default.
    const idleState = eceFlowState(
      baseEce({
        planStatus: 'idle',
        steps: [],
        failedAttempt: null,
      }),
    );
    const idleHtml = renderWithView(idleState, null, 'ece');
    expect(idleHtml).not.toContain('Plan events');
    expect(idleHtml).not.toContain('K8s events');
  });
});

describe('ECE replay markers and factual copy', () => {
  it('derives scrubber step markers for frame-driven ECE replays', () => {
    const f0 = eceFlowState(
      baseEce({
        planStatus: 'running',
        steps: baseEce().steps.map((s) => ({ ...s, status: 'pending' as const })),
      }),
    );
    const f1 = eceFlowState(baseEce({ planStatus: 'running' }));
    const f2 = eceFlowState(
      baseEce({
        planStatus: 'succeeded',
        steps: baseEce().steps.map((s) => ({ ...s, status: 'ok' as const })),
      }),
    );
    const replay: Replay = {
      v: 1,
      meta: {
        id: 'ece-patch',
        title: 'ECE patch 8.19.5 -> 8.19.23',
        flow: 'ece',
        kind: 'patch',
        source: 'recorded',
        recordedAt: '2026-12-21T21:30:00Z',
        durationMs: 20_000,
        outcome: 'ok',
      },
      frames: [
        { t: 0, state: f0 },
        { t: 5000, state: f1 },
        { t: 20_000, state: f2 },
      ],
      events: [],
    };
    const markers = stepMarkers(replay);
    expect(markers.some((m) => m.step === 'plan-validator' && m.kind === 'start')).toBe(true);
    expect(markers.some((m) => m.kind === 'end')).toBe(true);
  });

  it('keeps ECE_EXPLAIN factual and free of promotional wording', () => {
    const all = Object.values(ECE_EXPLAIN).join(' ');
    expect(all).toContain('PUT /api/v1/deployments');
    expect(all).toContain('growing then shrinking');
    expect(all).toContain('previous version');
    expect(all).not.toMatch(/seamless|effortless|best-in-class|world-class|magic/i);
  });

  it('distinguishes Synthetic replay (with origin), Recorded run (with date), and legacy illustrative replays across all four paths', () => {
    for (const flow of KNOWN_FLOWS) {
      const syn = parseReplayMeta({
        id: `synthetic-${flow}-1`,
        title: `${flow.toUpperCase()} upgrade`,
        flow,
        kind: 'upgrade',
        source: 'synthetic',
        origin: `synthetic (fake ${flow.toUpperCase()})`,
        recordedAt: '2026-12-21T21:21:57Z',
        durationMs: 60_000,
        outcome: 'ok',
      })!;
      expect(syn.source).toBe('synthetic');
      expect(syn.origin).toBe(`synthetic (fake ${flow.toUpperCase()})`);
      const synBadge = replayBadgeInfo(syn);
      expect(synBadge.main).toBe('Synthetic replay');
      expect(synBadge.sub).toBe(`fake ${flow.toUpperCase()} · 2026-12-21`);

      const rec = parseReplayMeta({
        id: `recorded-${flow}-1`,
        title: `${flow.toUpperCase()} live upgrade`,
        flow,
        kind: 'upgrade',
        source: 'recorded',
        origin: flow === 'ece' ? 'live ECE (2026-12-21)' : undefined,
        recordedAt: '2026-12-21T19:00:00Z',
        durationMs: 90_000,
        outcome: 'ok',
      })!;
      expect(rec.source).toBe('recorded');
      const recBadge = replayBadgeInfo(rec);
      expect(recBadge.main).toBe('Recorded run');
      expect(recBadge.sub).toContain('2026-12-21');
    }

    // Legacy ECK replays with no source field keep the current wording.
    const legacyPlain = parseReplayMeta({ id: 'gitops-legacy', title: 'GitOps patch', flow: 'gitops', recordedAt: '2026-12-19T15:00:00Z', durationMs: 1000 })!;
    expect(legacyPlain.source).toBe('illustrative');
    expect(replayBadgeInfo(legacyPlain)).toMatchObject({ main: 'Replay', sub: 'illustrative · not a real run' });

    const legacyBasedOn = parseReplayMeta({ id: 'helm-legacy', title: 'Helm major', flow: 'helm', basedOn: 'synth-run-01', recordedAt: '2026-12-20T20:11:34Z', durationMs: 1000 })!;
    expect(replayBadgeInfo(legacyBasedOn)).toMatchObject({ main: 'Replay', sub: 'real step events · cluster simulated' });

    // TopBar picker separates Recorded runs, Synthetic replays, and Illustrative groups.
    const eceSyn = parseReplayMeta({
      id: 'synthetic-ece-3zone-major',
      title: 'ECE 3-zone major upgrade: 8.19.23 to 9.4.9 — synthetic (fake ECE)',
      flow: 'ece',
      kind: 'upgrade',
      source: 'synthetic',
      origin: 'synthetic (fake ECE)',
      recordedAt: '2026-12-21T21:21:57Z',
      durationMs: 116_000,
      outcome: 'ok',
    })!;
    const eceRec = parseReplayMeta({
      id: 'live-ece-patch',
      title: 'ECE live patch: 8.19.5 to 8.19.23',
      flow: 'ece',
      kind: 'patch',
      source: 'recorded',
      origin: 'live ECE (2026-12-21)',
      recordedAt: '2026-12-21T16:19:43Z',
      durationMs: 317_000,
      outcome: 'ok',
    })!;
    const topBarHtml = renderToStaticMarkup(
      createElement(TopBar, {
        flows: KNOWN_FLOWS.map((name) => ({ name, live: false, replays: 1 })),
        flow: 'ece',
        onFlow: () => {},
        mode: 'replay',
        liveAvailable: false,
        liveFlow: null,
        onMode: () => {},
        replays: [eceRec, eceSyn, legacyPlain],
        replayId: eceSyn.id,
        onReplay: () => {},
        onProduction: () => {},
      }),
    );
    expect(topBarHtml).toContain('Recorded runs (from the bridge)');
    expect(topBarHtml).toContain('Synthetic replays (simulated)');
    expect(topBarHtml).toContain('Illustrative (hand-authored)');

    // Clean-slate mode (no recorded runs): default selection and picker work with only synthetic + illustrative replays.
    const mergedClean = mergeReplays([legacyPlain], [eceSyn]);
    expect(mergedClean.map((r) => r.id)).toEqual([legacyPlain.id, eceSyn.id]);
    const synthOnlyHtml = renderToStaticMarkup(
      createElement(TopBar, {
        flows: KNOWN_FLOWS.map((name) => ({ name, live: false, replays: name === 'ece' || name === 'gitops' ? 1 : 0 })),
        flow: 'gitops',
        onFlow: () => {},
        mode: 'replay',
        liveAvailable: false,
        liveFlow: null,
        onMode: () => {},
        replays: mergedClean,
        replayId: mergedClean[0].id,
        onReplay: () => {},
        onProduction: () => {},
      }),
    );
    expect(synthOnlyHtml).not.toContain('Recorded runs (from the bridge)');
    expect(synthOnlyHtml).toContain('Synthetic replays (simulated)');
    expect(synthOnlyHtml).toContain('Illustrative (hand-authored)');

    // Rendered ModeBadge in StoryBand shows "Synthetic replay" and "fake ECE", never "Recorded run".
    const state = eceFlowState(baseEce());
    const view: View = {
      mode: 'replay',
      flow: 'ece',
      state,
      run: null,
      events: [],
      observed: [],
      now: Date.parse('2026-12-21T21:31:35Z'),
      replay: eceSyn,
      app: readApp(null),
      speed: 1,
    };
    const storyHtml = renderToStaticMarkup(
      createElement(
        ViewContext.Provider,
        { value: view },
        createElement(StoryBand, { wallNow: view.now }),
      ),
    );
    expect(storyHtml).toContain('Synthetic replay');
    expect(storyHtml).toContain('fake ECE');
    expect(storyHtml).not.toContain('Recorded run');
  });
});
