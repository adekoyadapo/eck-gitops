// Writes a synthetic run as flow events, in the formats the real scripts emit:
// scripts/helm/runner.sh on the Helm path (titles, actors and targets on
// step.start, "(0m02s)" after every detail, "not run: …" for skipped steps)
// and scripts/lib/flow_events.sh on the GitOps path (bare step ids).
import type { Actor, EventStatus, FlowEvent, FlowName, PlanStep } from '../../src/contract.ts';

function mmss(ms: number): string {
  const s = Math.round(ms / 1000);
  return `${Math.floor(s / 60)}m${String(s % 60).padStart(2, '0')}s`;
}

export class Script {
  readonly events: FlowEvent[] = [];
  private ms: number;
  private plan: PlanStep[] = [];
  private started = new Map<string, number>();
  private runStartMs = 0;

  readonly flow: FlowName;
  readonly runId: string;

  constructor(flow: FlowName, runId: string, start: string) {
    this.flow = flow;
    this.runId = runId;
    this.ms = Date.parse(start);
  }

  get now(): number {
    return this.ms;
  }

  iso(ms = this.ms): string {
    return new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
  }

  /** HH:MM:SS, as in the roll summaries. */
  clock(ms = this.ms): string {
    return this.iso(ms).slice(11, 19);
  }

  wait(seconds: number): this {
    this.ms += Math.round(seconds * 1000);
    return this;
  }

  elapsed(): string {
    return mmss(this.ms - this.runStartMs);
  }

  private push(e: Omit<FlowEvent, 'v' | 'ts' | 'flow' | 'run_id'>): void {
    this.events.push({ v: 1, ts: this.iso(), flow: this.flow, run_id: this.runId, ...e } as FlowEvent);
  }

  runStart(o: { title: string; kind: string; command: string; scenario?: string; from?: string; to?: string; plan: PlanStep[]; actor?: Actor }): void {
    this.plan = o.plan;
    this.runStartMs = this.ms;
    const data: Record<string, unknown> = { kind: o.kind };
    if (o.scenario) data.scenario = o.scenario;
    if (o.from) data.from = o.from;
    if (o.to) data.to = o.to;
    data.plan = o.plan;
    this.push({ type: 'run.start', title: o.title, status: 'running', ...(o.actor ? { actor: o.actor } : {}), command: o.command, data });
  }

  /** Helm runner: step.start carries the plan's title, actor and target. */
  start(step: string, command: string): void {
    const p = this.plan.find((x) => x.id === step);
    this.started.set(step, this.ms);
    this.push({ type: 'step.start', step, title: p?.title ?? step, status: 'running', ...(p?.actor ? { actor: p.actor } : {}), ...(p?.target ? { target: p.target } : {}), command });
  }

  /** GitOps flow_step_start: only the step id and, when given, the command and actor. */
  bareStart(step: string, fields: { command?: string; actor?: Actor; target?: string } = {}): void {
    this.started.set(step, this.ms);
    this.push({ type: 'step.start', step, status: 'running', ...fields });
  }

  /** Helm runner: the detail gets the step duration appended. */
  end(step: string, status: Exclude<EventStatus, 'running'>, detail: string, extra = ''): void {
    const took = mmss(this.ms - (this.started.get(step) ?? this.ms));
    this.push({ type: 'step.end', step, status, detail: `${detail} (${extra}${took})` });
  }

  bareEnd(step: string, status: Exclude<EventStatus, 'running'>, detail?: string): void {
    this.push({ type: 'step.end', step, status, ...(detail ? { detail } : {}) });
  }

  note(step: string | null, detail: string, actor?: Actor, target?: string): void {
    this.push({ type: 'note', ...(step ? { step } : {}), ...(actor ? { actor } : {}), ...(target ? { target } : {}), detail });
  }

  /** Helm runner after a failure: every step that never ran is skipped with the reason. */
  skipRest(reason: string): void {
    const ended = new Set(this.events.filter((e) => e.type === 'step.end').map((e) => e.step));
    for (const p of this.plan) {
      if (ended.has(p.id) || this.started.has(p.id)) continue;
      this.push({ type: 'step.end', step: p.id, status: 'skipped', detail: `not run: ${reason}` });
    }
  }

  runEnd(status: 'ok' | 'failed' | 'rolled-back', detail?: string): void {
    this.push({ type: 'run.end', status, ...(detail ? { detail } : {}) });
  }
}
