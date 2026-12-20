import { describe, expect, it } from 'vitest';
import { parseEvent, parseFlowState, parseReplay } from './parse.ts';

describe('parseFlowState', () => {
  it('never throws and reports non-object input', () => {
    for (const raw of [null, undefined, 42, 'x', [], true]) {
      const s = parseFlowState(raw);
      expect(s.mode).toBe('idle');
      expect(s.elasticsearch).toEqual([]);
      expect(s.errors.length).toBe(1);
    }
  });

  it('keeps missing sections as null and ignores unknown fields', () => {
    const s = parseFlowState({ v: 1, mode: 'live', flow: 'helm', extra: { a: 1 }, elasticsearch: [{ name: 'es01', specVersion: '8.19.5', weird: true }] });
    expect(s.mode).toBe('live');
    expect(s.flow).toBe('helm');
    expect(s.kibana).toBeNull();
    expect(s.operator).toBeNull();
    expect(s.elasticsearch[0]).toMatchObject({ name: 'es01', specVersion: '8.19.5', health: 'unknown', nodeSets: [], upgradeInProgress: [] });
    expect('weird' in s.elasticsearch[0]).toBe(false);
  });

  it('turns an unreadable section into null with an error line', () => {
    const s = parseFlowState({ mode: 'live', kibana: 'broken', errors: ['collector: helm timed out'] });
    expect(s.kibana).toBeNull();
    expect(s.errors).toContain('collector: helm timed out');
    expect(s.errors.some((e) => e.includes('kibana'))).toBe(true);
  });

  it('drops malformed list items but keeps the good ones', () => {
    const s = parseFlowState({
      elasticsearch: [
        { name: 'es01', nodeSets: [{ name: 'data', statefulSet: 'es01-es-data', nodes: [{ name: 'es01-es-data-0', lifecycle: 'banana', ready: true }, 7, { noName: 1 }] }] },
        'garbage',
      ],
    });
    expect(s.elasticsearch).toHaveLength(1);
    const nodes = s.elasticsearch[0].nodeSets[0].nodes;
    expect(nodes).toHaveLength(1);
    expect(nodes[0].lifecycle).toBe('running');
    expect(nodes[0].roles).toEqual([]);
    expect(s.elasticsearch[0].nodeSets[0].desiredCount).toBe(1);
  });

  it('accepts flows it does not know yet in detected', () => {
    const s = parseFlowState({ detected: { gitops: true, operatorhub: true } });
    expect(s.detected.gitops).toBe(true);
    expect((s.detected as Record<string, boolean>).operatorhub).toBe(true);
    expect(s.detected.kubectl).toBe(false);
  });
});

describe('parseEvent', () => {
  it('rejects unknown types and keeps known fields', () => {
    expect(parseEvent({ type: 'bogus' })).toBeNull();
    const e = parseEvent({ v: 1, ts: 't', flow: 'gitops', run_id: 'r', type: 'note', detail: 'hi', seq: '4', future: 1 })!;
    expect(e).toEqual({ v: 1, ts: 't', flow: 'gitops', run_id: 'r', type: 'note', detail: 'hi', seq: 4 });
  });
});

describe('parseReplay', () => {
  it('sorts frames and events and fixes a short duration', () => {
    const r = parseReplay({
      meta: { id: 'x', flow: 'helm', durationMs: 1 },
      frames: [{ t: 500, state: {} }, { t: 0, state: {} }],
      events: [{ t: 900, type: 'run.end', ts: 'b' }, { t: 0, type: 'run.start', ts: 'a' }],
    })!;
    expect(r.frames.map((f) => f.t)).toEqual([0, 500]);
    expect(r.events.map((e) => e.t)).toEqual([0, 900]);
    expect(r.meta.durationMs).toBe(900);
    expect(r.meta.source).toBe('illustrative');
  });
  it('rejects a replay without frames or meta', () => {
    expect(parseReplay({ meta: { id: 'x' }, frames: [] })).toBeNull();
    expect(parseReplay({ frames: [{ t: 0, state: {} }] })).toBeNull();
  });
});
