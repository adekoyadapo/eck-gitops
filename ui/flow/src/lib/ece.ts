// Tolerant adapter and derivations for the Elastic Cloud Enterprise (ECE) flow
// (docs/flow/CONTRACT.md & tools/flow/flow_contract.py).
// Handles known and unknown ECE plan step IDs, 1–3 availability zones, failed
// plans where the deployment remains live on the previous version, optional
// traffic readings, and credential redaction for any displayed URL or text.
import type {
  Actor,
  AppState,
  EceActor,
  EceAttemptSummary,
  EceFailedAttempt,
  EceHopKind,
  EceInstance,
  EcePhase,
  EcePlanStep,
  EceResourceSummary,
  EceState,
  EceTraffic,
  EceZoneState,
  FlowEvent,
  FlowState,
  RunState,
  StepNote,
} from '../contract.ts';
import { normalizeEceActor } from './actors.ts';

type Obj = Record<string, unknown>;

function isObj(v: unknown): v is Obj {
  return typeof v === 'object' && v !== null && !Array.isArray(v);
}
function str(v: unknown, d = ''): string {
  return typeof v === 'string' ? v : typeof v === 'number' ? String(v) : d;
}
function nullStr(v: unknown): string | null {
  return typeof v === 'string' && v !== '' ? v : null;
}
function num(v: unknown, d = 0): number {
  const n = typeof v === 'number' ? v : typeof v === 'string' ? Number(v) : NaN;
  return Number.isFinite(n) ? n : d;
}
function optNum(v: unknown): number | undefined {
  const n = typeof v === 'number' ? v : typeof v === 'string' && v !== '' ? Number(v) : NaN;
  return Number.isFinite(n) ? n : undefined;
}
function bool(v: unknown, d = false): boolean {
  return typeof v === 'boolean' ? v : d;
}
function msOf(iso: string | null | undefined): number | null {
  if (!iso) return null;
  const n = Date.parse(iso);
  return Number.isFinite(n) ? n : null;
}

/**
 * Strips credentials from URLs (`https://user:pass@host` -> `https://host`),
 * curl `-u user:pass` flags, Authorization headers, and query secret params.
 */
export function redactCredentials(input: string): string {
  if (!input) return input;
  return input
    .replace(/\b(https?:\/\/)([^/\s@]+)@(?=[^\s/]+)/gi, '$1')
    .replace(/(?:--user|-u)\s+['"]?[^\s'"]+:[^\s'"]+['"]?/gi, '-u [redacted]')
    .replace(/\b(Authorization:\s*(?:Basic|Bearer|ApiKey)\s+)[^\s'"]+/gi, '$1[redacted]')
    .replace(/([?&](?:password|passwd|pwd|api_key|apikey|token|secret)=)[^&\s#]+/gi, '$1[redacted]');
}

function cleanStr(v: unknown, d = ''): string {
  return redactCredentials(str(v, d));
}
function cleanNullStr(v: unknown): string | null {
  const s = nullStr(v);
  return s === null ? null : redactCredentials(s);
}

// ---------------------------------------------------------------------------
// Hop kind (patch / minor / major)

function semverParts(v: string | null | undefined): [number, number, number] | null {
  const m = /(\d+)\.(\d+)\.(\d+)/.exec(v ?? '');
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}

export function inferHopKind(
  from: string | null | undefined,
  to: string | null | undefined,
  explicit?: string | null,
): EceHopKind | null {
  const norm = explicit?.toLowerCase().trim();
  if (norm === 'patch' || norm === 'minor' || norm === 'major') return norm;
  const a = semverParts(from);
  const b = semverParts(to);
  if (!a || !b) return null;
  if (a[0] !== b[0]) return 'major';
  if (a[1] !== b[1]) return 'minor';
  if (a[2] !== b[2]) return 'patch';
  return null;
}

// ---------------------------------------------------------------------------
// ECE_STEP_TABLE: kept identical to tools/flow/flow_contract.py & CONTRACT.md

interface StepMetaEntry {
  label: string;
  actor: EceActor;
  phase: EcePhase;
}

export const ECE_STEP_TABLE: Readonly<Record<string, StepMetaEntry>> = {
  'plan-validator': { label: 'Validate deployment plan', actor: 'ece-api', phase: 'submit-plan' },
  'log-initial-plan-data': { label: 'Record initial plan metadata', actor: 'ece-api', phase: 'submit-plan' },
  'detect-plan-strategy': { label: 'Select upgrade strategy', actor: 'ece-api', phase: 'submit-plan' },
  'calculate-incremental-elasticsearch-change': { label: 'Compute Elasticsearch topology diff', actor: 'ece-api', phase: 'plan-steps' },
  'calculate-incremental-kibana-change': { label: 'Compute Kibana topology diff', actor: 'ece-api', phase: 'plan-steps' },
  'resolve-instances-acls': { label: 'Resolve allocator network ACLs', actor: 'ece-api', phase: 'plan-steps' },
  'validate-plan-safety': { label: 'Check cluster upgrade safety', actor: 'ece-api', phase: 'plan-steps' },
  'validate-elasticsearch-plugin-versions': { label: 'Verify plugin compatibility', actor: 'ece-api', phase: 'plan-steps' },
  'validate-plan-prerequisites': { label: 'Verify plan prerequisites', actor: 'ece-api', phase: 'plan-steps' },
  'check-upgrade-rules': { label: 'Check version upgrade rules', actor: 'ece-api', phase: 'plan-steps' },
  'check-enterprise-license': { label: 'Verify platform license', actor: 'ece-api', phase: 'plan-steps' },
  'ensure-shield-system-key': { label: 'Ensure security system key', actor: 'ece-api', phase: 'plan-steps' },
  'ensure-keystore-password': { label: 'Verify Elasticsearch keystore', actor: 'ece-api', phase: 'plan-steps' },
  'ensure-app-auth-tokens': { label: 'Refresh service auth tokens', actor: 'ece-api', phase: 'plan-steps' },
  'ensure-service-tokens': { label: 'Ensure Kibana service tokens', actor: 'ece-api', phase: 'plan-steps' },
  'add-shield-user': { label: 'Sync internal platform user', actor: 'ece-api', phase: 'plan-steps' },
  'create-es-users': { label: 'Configure Kibana system users', actor: 'ece-api', phase: 'plan-steps' },
  'suspend-snapshotting': { label: 'Pause scheduled snapshots', actor: 'elasticsearch', phase: 'plan-steps' },
  'wait-for-pending-snapshot': { label: 'Wait for in-flight snapshot', actor: 'elasticsearch', phase: 'plan-steps' },
  'snapshot-before-change': { label: 'Take pre-upgrade snapshot', actor: 'elasticsearch', phase: 'plan-steps' },
  'ensure-s3-resources': { label: 'Verify snapshot storage', actor: 'ece-api', phase: 'plan-steps' },
  'get-snapshot-settings': { label: 'Load snapshot repository settings', actor: 'ece-api', phase: 'plan-steps' },
  'checking-for-read-only-indices': { label: 'Check for read-only indices', actor: 'kibana', phase: 'plan-steps' },
  'apply-plan': { label: 'Apply deployment plan', actor: 'ece-api', phase: 'plan-steps' },
  'set-user-settings': { label: 'Apply Elasticsearch user settings', actor: 'elasticsearch', phase: 'plan-steps' },
  'create-elasticsearch-instances': { label: 'Provision Elasticsearch containers', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'create-kibana-instances': { label: 'Provision Kibana containers', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'create-instances': { label: 'Provision candidate containers', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'generate-node-certificates': { label: 'Issue node TLS certificates', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'allocate-instances': { label: 'Allocate instances across zones', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'override-instance-data': { label: 'Apply instance configuration', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'update-initial-master-nodes': { label: 'Configure master election quorum', actor: 'elasticsearch', phase: 'per-zone-rolling' },
  'seed-instances': { label: 'Seed cluster discovery hosts', actor: 'elasticsearch', phase: 'per-zone-rolling' },
  'start-instances': { label: 'Start container instances', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'wait-until-running': { label: 'Wait for instances to start', actor: 'elasticsearch', phase: 'per-zone-rolling' },
  'rolling-upgrade': { label: 'Roll instances zone by zone', actor: 'elasticsearch', phase: 'per-zone-rolling' },
  'rolling-restart': { label: 'Restart instances zone by zone', actor: 'elasticsearch', phase: 'per-zone-rolling' },
  'kibana-upgrade': { label: 'Roll Kibana instances', actor: 'kibana', phase: 'per-zone-rolling' },
  'resize-instances': { label: 'Resize allocator containers', actor: 'ece-allocator', phase: 'per-zone-rolling' },
  'cluster-update-settings': { label: 'Update cluster routing settings', actor: 'elasticsearch', phase: 'per-zone-rolling' },
  'wait-until-masters-elected': { label: 'Wait for master election', actor: 'elasticsearch', phase: 'verify' },
  'verify-non-split': { label: 'Verify cluster quorum', actor: 'elasticsearch', phase: 'verify' },
  'waiting-for-cluster-healthy': { label: 'Wait for cluster health', actor: 'elasticsearch', phase: 'verify' },
  'wait-elasticsearch-version': { label: 'Wait for Elasticsearch target version', actor: 'kibana', phase: 'verify' },
  'wait-until-elasticsearch-is-accessible': { label: 'Verify Kibana to Elasticsearch link', actor: 'kibana', phase: 'verify' },
  'set-maintenance': { label: 'Clear maintenance mode', actor: 'ece-allocator', phase: 'verify' },
  'apply-cluster-license': { label: 'Apply cluster license', actor: 'elasticsearch', phase: 'verify' },
  'apply-monitoring-config': { label: 'Configure cluster monitoring', actor: 'elasticsearch', phase: 'verify' },
  'apply-curation-settings': { label: 'Configure index curation', actor: 'elasticsearch', phase: 'verify' },
  'apply-plan-settings': { label: 'Apply cluster plan settings', actor: 'elasticsearch', phase: 'verify' },
  'configure-sso-role-mappings': { label: 'Configure Kibana role mappings', actor: 'kibana', phase: 'verify' },
  'remove-unused-service-tokens': { label: 'Remove retired service tokens', actor: 'kibana', phase: 'verify' },
  'post-plan-cleanup': { label: 'Run post-upgrade cleanup', actor: 'ece-api', phase: 'verify' },
  'clean-up': { label: 'Retire replaced instances', actor: 'ece-allocator', phase: 'verify' },
  cleanup: { label: 'Retire replaced instances', actor: 'ece-allocator', phase: 'verify' },
  'locks-release': { label: 'Release deployment plan lock', actor: 'ece-api', phase: 'verify' },
  'rollback-clean-up': { label: 'Clean up failed candidate instances', actor: 'ece-allocator', phase: 'failed' },
  'stop-instances': { label: 'Stop instances', actor: 'ece-allocator', phase: 'plan-steps' },
  'wait-until-stopped': { label: 'Wait for instances to stop', actor: 'ece-allocator', phase: 'plan-steps' },
  'deallocate-instances': { label: 'Deallocate allocator capacity', actor: 'ece-allocator', phase: 'plan-steps' },
  'wait-until-deallocated': { label: 'Wait for capacity release', actor: 'ece-allocator', phase: 'plan-steps' },
  'delete-instances': { label: 'Remove stopped containers', actor: 'ece-allocator', phase: 'plan-steps' },
  'plan-completed': { label: 'Finalize plan attempt', actor: 'ece-api', phase: 'done' },
};

/** Safe human-readable fallback label for an unlisted ECE step_id (matches flow_contract.py). */
export function fallbackEceStepLabel(rawStepId: string): string {
  const trimmed = rawStepId.trim();
  const words = trimmed.split(/[-_./:\s]+/).filter(Boolean);
  if (words.length === 0) return trimmed ? `Step (${trimmed})` : 'Step (unknown)';
  const human = words.join(' ');
  return human[0].toUpperCase() + human.slice(1);
}

export interface StepLabelResult {
  label: string;
  rawId: string;
  known: boolean;
  actor: EceActor;
  phase: EcePhase;
  tooltip: string;
}

/**
 * Resolves friendly metadata for any ECE step_id. Unknown step IDs never crash
 * or disappear: they render with a humanized fallback label and keep the raw id
 * in the tooltip.
 */
export function eceStepMeta(
  id: string | null | undefined,
  resource: 'elasticsearch' | 'kibana' = 'elasticsearch',
  providedLabel?: string | null,
  providedKnown?: boolean,
): StepLabelResult {
  const rawId = (id ?? '').trim() || 'unknown-step';
  const entry = ECE_STEP_TABLE[rawId];
  if (entry) {
    let { label, actor } = entry;
    const { phase } = entry;
    if (resource === 'kibana' && (rawId === 'rolling-upgrade' || rawId === 'wait-until-running')) {
      label = rawId === 'rolling-upgrade' ? 'Roll Kibana instances' : 'Wait for Kibana instances to start';
      actor = 'kibana';
    }
    const custom = providedLabel?.trim();
    const finalLabel = custom && custom !== rawId ? redactCredentials(custom) : label;
    return {
      label: finalLabel,
      rawId,
      known: providedKnown ?? true,
      actor,
      phase,
      tooltip: `${finalLabel} (${rawId})`,
    };
  }
  const custom = providedLabel?.trim();
  const fallback = custom && custom !== rawId ? redactCredentials(custom) : fallbackEceStepLabel(rawId);
  const known = providedKnown ?? false;
  const actor: EceActor = resource === 'kibana' ? 'kibana' : 'ece-api';
  return {
    label: fallback,
    rawId,
    known,
    actor,
    phase: 'plan-steps',
    tooltip: `${fallback} (step id: ${rawId})`,
  };
}

// ---------------------------------------------------------------------------
// Parsing FlowState.ece (tolerant of missing optional fields & snake_case)

const ECE_PHASES: readonly EcePhase[] = [
  'preflight', 'submit-plan', 'plan-steps', 'per-zone-rolling', 'verify', 'done', 'failed',
];
const ECE_PLAN_STATUSES = ['idle', 'running', 'succeeded', 'failed', 'rolled-back'] as const;

function parsePhase(v: unknown, fallback: EcePhase = 'plan-steps'): EcePhase {
  return typeof v === 'string' && (ECE_PHASES as readonly string[]).includes(v) ? (v as EcePhase) : fallback;
}

function parseEceActor(v: unknown, fallback: EceActor = 'ece-api'): EceActor {
  const norm = normalizeEceActor(typeof v === 'string' ? v : null);
  if (norm === 'engineer' || norm === 'ece-api' || norm === 'ece-allocator' || norm === 'elasticsearch' || norm === 'kibana') {
    return norm;
  }
  return fallback;
}

function parseStepStatus(status: unknown, stage?: unknown): EcePlanStep['status'] {
  const s = str(status).toLowerCase().trim();
  const stg = str(stage).toLowerCase().trim();
  if (s === 'failed' || s === 'error' || s === 'failure' || stg === 'failed' || stg === 'error') return 'failed';
  if (stg === 'in_progress' || stg === 'starting' || stg === 'running') return 'running';
  if (s === 'running' || s === 'in_progress' || s === 'starting') return 'running';
  if (s === 'ok' || s === 'done' || s === 'completed' || s === 'success' || s === 'succeeded') {
    return stg === 'pending' ? 'pending' : 'ok';
  }
  return 'pending';
}

function parseEceInstance(raw: unknown, fallbackZone = 'zone-1', fallbackResource: 'elasticsearch' | 'kibana' = 'elasticsearch'): EceInstance | null {
  if (!isObj(raw)) return null;
  const name = str(raw.name ?? raw.instance_name).trim();
  if (!name) return null;
  const resource: 'elasticsearch' | 'kibana' =
    raw.resource === 'kibana' || raw.component === 'kibana' ? 'kibana' : fallbackResource;
  const zone = str(raw.zone ?? raw.logical_zone, fallbackZone);
  const healthy = typeof raw.healthy === 'boolean' ? raw.healthy : false;
  const containerStarted =
    typeof raw.containerStarted === 'boolean'
      ? raw.containerStarted
      : bool(raw.container_started, healthy);
  const running =
    typeof raw.running === 'boolean'
      ? raw.running
      : typeof raw.service_running === 'boolean'
        ? raw.service_running
        : healthy;
  const maintenanceMode =
    typeof raw.maintenanceMode === 'boolean'
      ? raw.maintenanceMode
      : bool(raw.maintenance_mode, false);
  const memObj = isObj(raw.memory) ? raw.memory : null;
  const memoryMb = optNum(raw.memoryMb ?? raw.memory_mb ?? memObj?.instance_capacity) ?? null;
  const rolesRaw = Array.isArray(raw.roles) ? raw.roles : Array.isArray(raw.node_roles) ? raw.node_roles : [];
  const roles = rolesRaw.filter((x): x is string => typeof x === 'string');
  const inst: EceInstance = {
    name: cleanStr(name),
    resource,
    zone: cleanStr(zone),
    allocatorId: cleanNullStr(raw.allocatorId ?? raw.allocator_id ?? raw.allocator),
    version: nullStr(raw.version ?? raw.service_version),
    running,
    healthy,
    containerStarted,
    maintenanceMode,
    roles,
    memoryMb: memoryMb !== null ? Math.round(memoryMb) : null,
  };
  if (typeof raw.isMaster === 'boolean') inst.isMaster = raw.isMaster;
  return inst;
}

function parseEceZone(raw: unknown, idx: number): EceZoneState | null {
  if (!isObj(raw)) return null;
  const zone = cleanStr(raw.zone ?? raw.id ?? raw.name, `zone-${idx + 1}`);
  const instRaw = Array.isArray(raw.instances) ? raw.instances : Array.isArray(raw.nodes) ? raw.nodes : [];
  const instances = instRaw.map((x) => parseEceInstance(x, zone)).filter((x): x is EceInstance => x !== null);
  const allocRaw = Array.isArray(raw.allocatorIds)
    ? raw.allocatorIds
    : typeof raw.allocator === 'string' && raw.allocator
      ? [raw.allocator]
      : [];
  const allocatorIds = [
    ...new Set([
      ...allocRaw.filter((x): x is string => typeof x === 'string' && x !== '').map(redactCredentials),
      ...instances.map((i) => i.allocatorId).filter((x): x is string => Boolean(x)),
    ]),
  ];
  const healthy =
    typeof raw.healthy === 'boolean'
      ? raw.healthy
      : instances.length > 0
        ? instances.every((i) => i.running && i.healthy)
        : false;
  return {
    zone,
    allocatorIds,
    healthy,
    instances,
  };
}

function parseResourceSummary(raw: unknown, defaultRef: string, resourceKind: 'elasticsearch' | 'kibana'): EceResourceSummary | null {
  if (!isObj(raw)) return null;
  const instRaw = Array.isArray(raw.instances) ? raw.instances : [];
  const instances = instRaw
    .map((x) => parseEceInstance(x, 'zone-1', resourceKind))
    .filter((x): x is EceInstance => x !== null);
  const out: EceResourceSummary = {
    refId: cleanStr(raw.refId ?? raw.ref_id ?? raw.name, defaultRef),
    status: cleanNullStr(raw.status),
    healthy: bool(raw.healthy, false),
    currentVersion: nullStr(raw.currentVersion ?? raw.current_version ?? raw.version),
    targetVersion: nullStr(raw.targetVersion ?? raw.target_version),
    zoneCount: Math.max(0, Math.round(num(raw.zoneCount ?? raw.zone_count, instances.length ? 1 : 0))),
    instances,
  };
  if (raw.masterInstance !== undefined) out.masterInstance = cleanNullStr(raw.masterInstance);
  if (raw.endpoint !== undefined) out.endpoint = cleanNullStr(raw.endpoint);
  return out;
}

function parseEceStep(raw: unknown): EcePlanStep | null {
  if (!isObj(raw)) return null;
  const id = str(raw.id ?? raw.step_id ?? raw.stepId).trim();
  if (!id) return null;
  const resource: 'elasticsearch' | 'kibana' = raw.resource === 'kibana' ? 'kibana' : 'elasticsearch';
  const providedLabel = nullStr(raw.label ?? raw.title);
  const providedKnown = typeof raw.known === 'boolean' ? raw.known : undefined;
  const meta = eceStepMeta(id, resource, providedLabel, providedKnown);
  const status = parseStepStatus(raw.status, raw.stage);
  let detail = cleanNullStr(raw.detail ?? raw.message ?? raw.error);
  if (!detail && Array.isArray(raw.info_log) && raw.info_log.length > 0) {
    const last = raw.info_log[raw.info_log.length - 1];
    if (isObj(last) && typeof last.message === 'string' && last.message) {
      detail = redactCredentials(last.message);
    }
  }
  const durationMs = optNum(raw.durationMs ?? raw.duration_ms) ?? null;
  const step: EcePlanStep = {
    id,
    label: meta.label,
    known: meta.known,
    resource,
    actor: parseEceActor(raw.actor, meta.actor),
    phase: parsePhase(raw.phase, meta.phase),
    status,
    stage: cleanNullStr(raw.stage),
    startedAt: nullStr(raw.startedAt ?? raw.started_at),
    endedAt: nullStr(raw.endedAt ?? raw.ended_at),
    durationMs,
  };
  if (detail) step.detail = detail;
  return step;
}

function parseFailedAttempt(raw: unknown): EceFailedAttempt | null {
  if (!isObj(raw)) return null;
  const failedStepId = nullStr(raw.failedStepId ?? raw.failed_step_id);
  const rawStepLabel = nullStr(raw.failedStepLabel ?? raw.failed_step_label);
  const failedStepLabel = failedStepId ? eceStepMeta(failedStepId, 'elasticsearch', rawStepLabel).label : rawStepLabel;
  return {
    attemptId: cleanNullStr(raw.attemptId ?? raw.attempt_id ?? raw.plan_attempt_id),
    targetVersion: nullStr(raw.targetVersion ?? raw.target_version),
    failedStepId,
    failedStepLabel,
    error: cleanStr(raw.error ?? raw.message, 'Plan attempt failed'),
    startedAt: nullStr(raw.startedAt ?? raw.started_at),
    endedAt: nullStr(raw.endedAt ?? raw.ended_at),
    rolledBack: bool(raw.rolledBack ?? raw.rolled_back, false),
    stayedOnPreviousVersion: bool(raw.stayedOnPreviousVersion ?? raw.stayed_on_previous_version, true),
    previousVersion: nullStr(raw.previousVersion ?? raw.previous_version),
  };
}

function parseAttemptSummary(raw: unknown): EceAttemptSummary | null {
  if (!isObj(raw)) return null;
  const attemptId = cleanStr(raw.attemptId ?? raw.attempt_id ?? raw.plan_attempt_id);
  if (!attemptId) return null;
  const s = str(raw.status).toLowerCase();
  const status: EceAttemptSummary['status'] =
    s === 'failed' || s === 'error' ? 'failed' : s === 'rolled-back' ? 'rolled-back' : 'succeeded';
  const out: EceAttemptSummary = {
    attemptId,
    version: nullStr(raw.version),
    status,
    healthy: bool(raw.healthy, status === 'succeeded'),
    startedAt: nullStr(raw.startedAt ?? raw.started_at),
    endedAt: nullStr(raw.endedAt ?? raw.ended_at),
    durationMs: optNum(raw.durationMs ?? raw.duration_ms) ?? null,
  };
  const err = cleanNullStr(raw.error);
  if (err) out.error = err;
  return out;
}

function epochToIso(v: number): string {
  const msVal = v > 1e11 ? v : v * 1000;
  return new Date(msVal).toISOString().replace(/\.\d{3}Z$/, 'Z');
}

export function parseEceTraffic(raw: unknown): EceTraffic | null {
  if (!isObj(raw)) return null;
  const modeRaw = str(raw.mode ?? raw.trafficMode).toLowerCase();
  const mode: EceTraffic['mode'] =
    modeRaw === 'peak' || modeRaw === 'offpeak' || modeRaw === 'stop' ? modeRaw : null;
  const readsOk = Math.max(0, Math.round(num(raw.readsOk ?? raw.reads_ok, 0)));
  const readsErr = Math.max(0, Math.round(num(raw.readsErr ?? raw.reads_err, 0)));
  const writesOk = Math.max(0, Math.round(num(raw.writesOk ?? raw.writes_ok, 0)));
  const writesErr = Math.max(0, Math.round(num(raw.writesErr ?? raw.writes_err, 0)));

  let failedWindows = Math.max(0, Math.round(num(raw.failedWindows, 0)));
  let failedWindow: EceTraffic['failedWindow'] = null;

  if (isObj(raw.failedWindow)) {
    const firstAt = str(raw.failedWindow.firstAt);
    const lastAt = str(raw.failedWindow.lastAt, firstAt);
    const seconds = Math.max(0, Math.round(num(raw.failedWindow.seconds, 1)));
    if (firstAt) failedWindow = { firstAt, lastAt, seconds };
  } else if (Array.isArray(raw.failed_windows) && raw.failed_windows.length > 0) {
    const nums = raw.failed_windows.map((x) => Number(x)).filter(Number.isFinite);
    failedWindows = nums.length;
    if (nums.length > 0) {
      const firstAt = epochToIso(nums[0]);
      const lastAt = epochToIso(nums[nums.length - 1]);
      failedWindow = { firstAt, lastAt, seconds: Math.max(1, Math.round(nums[nums.length - 1] - nums[0]) + 1) };
    }
  }

  return {
    mode,
    readsOk,
    readsErr,
    writesOk,
    writesErr,
    failedWindows,
    failedWindow,
  };
}

export function parseEce(raw: unknown): EceState | null {
  if (!isObj(raw)) return null;
  const elasticsearch = parseResourceSummary(raw.elasticsearch, 'main-elasticsearch', 'elasticsearch');
  const kibana = parseResourceSummary(raw.kibana, 'main-kibana', 'kibana');

  const currentVersion = nullStr(raw.currentVersion ?? raw.current_version) ?? elasticsearch?.currentVersion ?? null;
  const targetVersion = nullStr(raw.targetVersion ?? raw.target_version) ?? elasticsearch?.targetVersion ?? null;
  const previousVersion = nullStr(raw.previousVersion ?? raw.previous_version);
  const kibanaVersion = nullStr(raw.kibanaVersion ?? raw.kibana_version) ?? kibana?.currentVersion ?? null;
  const kibanaTargetVersion = nullStr(raw.kibanaTargetVersion ?? raw.kibana_target_version) ?? kibana?.targetVersion ?? null;

  const hopKind = inferHopKind(
    previousVersion ?? currentVersion,
    targetVersion,
    nullStr(raw.hopKind ?? raw.hop_kind),
  );

  const stepsRaw = Array.isArray(raw.steps)
    ? raw.steps
    : Array.isArray(raw.plan_attempt_log)
      ? raw.plan_attempt_log
      : [];
  const steps = stepsRaw.map(parseEceStep).filter((s): s is EcePlanStep => s !== null);

  let zones: EceZoneState[] = Array.isArray(raw.zones)
    ? raw.zones.map((z, i) => parseEceZone(z, i)).filter((z): z is EceZoneState => z !== null)
    : [];

  if (zones.length === 0 && (elasticsearch?.instances.length || kibana?.instances.length)) {
    const allInsts = [...(elasticsearch?.instances ?? []), ...(kibana?.instances ?? [])];
    const byZone = new Map<string, EceInstance[]>();
    for (const inst of allInsts) {
      byZone.set(inst.zone, [...(byZone.get(inst.zone) ?? []), inst]);
    }
    zones = [...byZone.entries()].map(([zone, insts]) => ({
      zone,
      allocatorIds: [...new Set(insts.map((i) => i.allocatorId).filter((x): x is string => Boolean(x)))],
      healthy: insts.every((i) => i.running && i.healthy),
      instances: insts,
    }));
  }

  const rawZoneCount = optNum(raw.zoneCount ?? raw.zone_count);
  const zoneCount = Math.min(3, Math.max(0, rawZoneCount !== undefined ? Math.round(rawZoneCount) : zones.length));

  const healthy =
    typeof raw.healthy === 'boolean'
      ? raw.healthy
      : elasticsearch
        ? elasticsearch.healthy
        : zones.length > 0
          ? zones.every((z) => z.healthy)
          : false;

  const degraded = bool(raw.degraded, false);
  const error = cleanNullStr(raw.error);
  const failedAttempt = parseFailedAttempt(raw.failedAttempt ?? raw.failed_attempt);

  const rawPlanStatus = str(raw.planStatus ?? raw.plan_status).toLowerCase();
  let planStatus: EceState['planStatus'] = 'idle';
  if ((ECE_PLAN_STATUSES as readonly string[]).includes(rawPlanStatus)) {
    planStatus = rawPlanStatus as EceState['planStatus'];
  } else if (failedAttempt || steps.some((s) => s.status === 'failed')) {
    planStatus = 'failed';
  } else if (steps.some((s) => s.status === 'running')) {
    planStatus = 'running';
  } else if (steps.length > 0 && steps.every((s) => s.status === 'ok')) {
    planStatus = 'succeeded';
  }

  const stayedOnPreviousVersion =
    typeof raw.stayedOnPreviousVersion === 'boolean'
      ? raw.stayedOnPreviousVersion
      : failedAttempt
        ? failedAttempt.stayedOnPreviousVersion
        : planStatus === 'failed' && Boolean(currentVersion) && healthy;

  const history = Array.isArray(raw.history)
    ? raw.history.map(parseAttemptSummary).filter((h): h is EceAttemptSummary => h !== null)
    : [];

  const elapsedSecRaw = optNum(raw.elapsedSeconds ?? raw.elapsed_seconds);
  const elapsedMsRaw = optNum(raw.elapsedMs ?? raw.elapsed_ms);
  const elapsedSeconds =
    elapsedSecRaw !== undefined
      ? elapsedSecRaw
      : elapsedMsRaw !== undefined
        ? Math.round(elapsedMsRaw / 1000)
        : null;

  const out: EceState = {
    deploymentId: cleanNullStr(raw.deploymentId ?? raw.deployment_id),
    deploymentName: cleanNullStr(raw.deploymentName ?? raw.deployment_name),
    region: cleanNullStr(raw.region),
    status: cleanNullStr(raw.status),
    healthy,
    degraded,
    error,
    currentVersion,
    targetVersion,
    previousVersion,
    kibanaVersion,
    kibanaTargetVersion,
    hopKind,
    phase: parsePhase(raw.phase, planStatus === 'failed' ? 'failed' : planStatus === 'succeeded' ? 'done' : 'plan-steps'),
    planAttemptId: cleanNullStr(raw.planAttemptId ?? raw.plan_attempt_id),
    planStatus,
    stayedOnPreviousVersion,
    failedAttempt,
    startedAt: nullStr(raw.startedAt ?? raw.started_at),
    endedAt: nullStr(raw.endedAt ?? raw.ended_at),
    elapsedSeconds,
    zoneCount,
    zones,
    elasticsearch,
    kibana,
    steps,
    history,
  };

  if (raw.traffic !== undefined && raw.traffic !== null) {
    const t = parseEceTraffic(raw.traffic);
    if (t) out.traffic = t;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Derived ECE view model

export type EceZoneVisual = 'healthy' | 'growing' | 'shrinking' | 'upgrading' | 'degraded';

export interface EceZoneView extends EceZoneState {
  visual: EceZoneVisual;
  visualLabel: string;
  esInstances: EceInstance[];
  kbInstances: EceInstance[];
}

export interface EceViewStep {
  id: string;
  label: string;
  rawId: string;
  known: boolean;
  tooltip: string;
  resource: 'elasticsearch' | 'kibana';
  actor: Actor;
  phase: EcePhase;
  status: 'pending' | 'running' | 'ok' | 'failed' | 'skipped';
  stage: string | null;
  startedAt: string | null;
  endedAt: string | null;
  durationMs: number | null;
  detail: string | null;
  command?: string;
  notes: StepNote[];
}

export interface EceFailedPlanInfo {
  attemptId: string | null;
  targetVersion: string | null;
  failedStepId: string | null;
  failedStepLabel: string | null;
  error: string;
  rolledBack: boolean;
  stayedOnPreviousVersion: boolean;
  liveVersion: string | null;
}

export interface EceTrafficView {
  mode: 'peak' | 'offpeak' | 'stop' | null;
  ok: number;
  err: number;
  readsOk: number;
  readsErr: number;
  writesOk: number;
  writesErr: number;
  failedWindows: number;
  failedWindowText: string;
}

export interface EceDerivedView {
  deploymentId: string | null;
  deploymentName: string;
  region: string | null;
  endpoint: string | null;
  healthy: boolean;
  degraded: boolean;
  apiError: string | null;
  phase: EcePhase;
  hopKind: EceHopKind | null;
  currentVersion: string | null;
  targetVersion: string | null;
  previousVersion: string | null;
  kibanaVersion: string | null;
  kibanaTargetVersion: string | null;
  planStatus: 'idle' | 'running' | 'succeeded' | 'failed' | 'rolled-back';
  planAttemptId: string | null;
  elapsedMs: number | null;
  zoneCount: number;
  zones: EceZoneView[];
  steps: EceViewStep[];
  history: EceAttemptSummary[];
  failedPlan: EceFailedPlanInfo | null;
  traffic: EceTrafficView | null;
  elasticsearch: EceResourceSummary | null;
  kibana: EceResourceSummary | null;
}

function classifyZone(z: EceZoneState, targetVersion: string | null): { visual: EceZoneVisual; visualLabel: string } {
  const esInsts = z.instances.filter((i) => i.resource === 'elasticsearch');
  const versions = new Set(esInsts.map((i) => i.version).filter(Boolean));
  if (versions.size > 1) {
    if (esInsts.some((i) => i.maintenanceMode)) return { visual: 'shrinking', visualLabel: 'Shrinking' };
    return { visual: 'growing', visualLabel: 'Growing' };
  }
  if (esInsts.some((i) => i.maintenanceMode || (i.containerStarted && !i.running))) {
    return { visual: 'upgrading', visualLabel: 'Rolling' };
  }
  if (targetVersion && esInsts.some((i) => i.version && i.version !== targetVersion && !i.healthy)) {
    return { visual: 'upgrading', visualLabel: 'Upgrading' };
  }
  if (z.healthy) return { visual: 'healthy', visualLabel: 'Healthy' };
  return { visual: 'degraded', visualLabel: 'Unhealthy' };
}

function formatTrafficWindow(t: EceTraffic): string {
  if (!t.failedWindow && t.failedWindows === 0) return 'none';
  if (t.failedWindow) {
    const start = t.failedWindow.firstAt.slice(11, 19) || t.failedWindow.firstAt;
    const end = t.failedWindow.lastAt.slice(11, 19) || t.failedWindow.lastAt;
    return start === end
      ? `${start} (${t.failedWindow.seconds}s)`
      : `${start}–${end} (${t.failedWindow.seconds}s)`;
  }
  return `${t.failedWindows}s with errors`;
}

function toTrafficView(t: EceTraffic): EceTrafficView {
  return {
    mode: t.mode,
    ok: t.readsOk + t.writesOk,
    err: t.readsErr + t.writesErr,
    readsOk: t.readsOk,
    readsErr: t.readsErr,
    writesOk: t.writesOk,
    writesErr: t.writesErr,
    failedWindows: t.failedWindows,
    failedWindowText: formatTrafficWindow(t),
  };
}

function trafficFromApp(app: AppState | null): EceTrafficView | null {
  if (!app || !isObj(app.stats)) return null;
  const parsed = parseEceTraffic({ mode: app.trafficMode, ...app.stats });
  return parsed ? toTrafficView(parsed) : null;
}

export function deriveEceView(state: FlowState, run: RunState | null, now: number): EceDerivedView {
  const ece = state.ece ?? null;

  const eceIdleWhileRunStarting =
    Boolean(run && run.status === 'running') &&
    ece !== null &&
    ece.planStatus !== 'running' &&
    ece.planStatus !== 'failed' &&
    ece.targetVersion === null;

  const currentVersion = ece?.currentVersion ?? run?.from ?? null;
  const targetVersion = ece?.targetVersion ?? run?.to ?? currentVersion;
  const previousVersion = ece?.previousVersion ?? run?.from ?? null;
  const hopKind = eceIdleWhileRunStarting
    ? inferHopKind(currentVersion, targetVersion, run?.kind)
    : inferHopKind(previousVersion ?? currentVersion, targetVersion, ece?.hopKind ?? run?.kind);

  const healthy = ece?.healthy ?? false;
  const degraded = ece?.degraded ?? false;
  const apiError = ece?.error ?? null;

  let steps: EceViewStep[] = [];
  if (ece && ece.steps.length > 0) {
    steps = ece.steps.map((s) => {
      const meta = eceStepMeta(s.id, s.resource, s.label, s.known);
      const dur =
        s.durationMs ??
        (msOf(s.startedAt) !== null ? Math.max(0, (msOf(s.endedAt) ?? now) - (msOf(s.startedAt) ?? now)) : null);
      return {
        id: s.id,
        label: meta.label,
        rawId: meta.rawId,
        known: meta.known,
        tooltip: meta.tooltip,
        resource: s.resource,
        actor: s.actor,
        phase: s.phase,
        status: s.status,
        stage: s.stage,
        startedAt: s.startedAt,
        endedAt: s.endedAt,
        durationMs: dur,
        detail: s.detail ? redactCredentials(s.detail) : null,
        notes: [],
      };
    });
  } else if (run && run.steps.length > 0) {
    steps = run.steps.map((s) => {
      const resource: 'elasticsearch' | 'kibana' =
        s.actor === 'kibana' || s.target?.includes('kibana') ? 'kibana' : 'elasticsearch';
      const meta = eceStepMeta(s.id, resource, s.title);
      const mappedActor = normalizeEceActor(s.actor) ?? meta.actor;
      const status: EceViewStep['status'] =
        s.status === 'rolled-back' ? 'skipped' : s.status;
      const dur =
        msOf(s.startedAt) !== null ? Math.max(0, (msOf(s.endedAt) ?? now) - (msOf(s.startedAt) ?? now)) : null;
      return {
        id: s.id,
        label: meta.label,
        rawId: meta.rawId,
        known: meta.known,
        tooltip: meta.tooltip,
        resource,
        actor: mappedActor,
        phase: meta.phase,
        status,
        stage: null,
        startedAt: s.startedAt,
        endedAt: s.endedAt,
        durationMs: dur,
        detail: s.detail ? redactCredentials(s.detail) : null,
        command: s.command ? redactCredentials(s.command) : undefined,
        notes: s.notes.map((n) => ({ ...n, detail: redactCredentials(n.detail) })),
      };
    });
  }

  const zones: EceZoneView[] = (ece?.zones ?? []).map((z) => {
    const { visual, visualLabel } = classifyZone(z, targetVersion);
    return {
      ...z,
      visual,
      visualLabel,
      esInstances: z.instances.filter((i) => i.resource === 'elasticsearch'),
      kbInstances: z.instances.filter((i) => i.resource === 'kibana'),
    };
  });
  const zoneCount = ece ? Math.max(ece.zoneCount, zones.length) : zones.length;

  const startMs = msOf(ece?.startedAt ?? run?.startedAt);
  const endMs = msOf(ece?.endedAt ?? run?.endedAt);
  const elapsedMs =
    ece?.elapsedSeconds !== null && ece?.elapsedSeconds !== undefined
      ? Math.max(0, Math.round(ece.elapsedSeconds * 1000))
      : startMs !== null
        ? Math.max(0, (endMs ?? now) - startMs)
        : null;

  let planStatus: EceDerivedView['planStatus'] = eceIdleWhileRunStarting ? 'running' : (ece?.planStatus ?? 'idle');
  if (planStatus === 'idle' && run) {
    if (run.status === 'running') planStatus = 'running';
    else if (run.status === 'ok') planStatus = 'succeeded';
    else if (run.status === 'failed') planStatus = 'failed';
    else if (run.status === 'rolled-back') planStatus = 'rolled-back';
  }

  let failedPlan: EceFailedPlanInfo | null = null;
  if (ece?.failedAttempt) {
    const fa = ece.failedAttempt;
    failedPlan = {
      attemptId: fa.attemptId,
      targetVersion: fa.targetVersion ?? targetVersion,
      failedStepId: fa.failedStepId,
      failedStepLabel: fa.failedStepId
        ? eceStepMeta(fa.failedStepId, 'elasticsearch', fa.failedStepLabel).label
        : fa.failedStepLabel,
      error: redactCredentials(fa.error),
      rolledBack: fa.rolledBack,
      stayedOnPreviousVersion: fa.stayedOnPreviousVersion || ece.stayedOnPreviousVersion,
      liveVersion: fa.previousVersion ?? currentVersion ?? previousVersion,
    };
  } else if (planStatus === 'failed') {
    const failedStep = steps.find((s) => s.status === 'failed') ?? null;
    const runFailed = run?.steps.find((s) => s.status === 'failed' && s.expect !== 'failed') ?? null;
    const errText =
      apiError ??
      failedStep?.detail ??
      runFailed?.detail ??
      run?.notes?.at(-1)?.detail ??
      'ECE deployment plan failed';
    failedPlan = {
      attemptId: ece?.planAttemptId ?? null,
      targetVersion,
      failedStepId: failedStep?.id ?? runFailed?.id ?? null,
      failedStepLabel: failedStep?.label ?? (runFailed ? eceStepMeta(runFailed.id, 'elasticsearch', runFailed.title).label : null),
      error: redactCredentials(errText),
      rolledBack: false,
      stayedOnPreviousVersion:
        ece?.stayedOnPreviousVersion ?? (Boolean(currentVersion) && (healthy || currentVersion !== targetVersion)),
      liveVersion: currentVersion ?? previousVersion,
    };
  }

  const traffic = ece?.traffic ? toTrafficView(ece.traffic) : trafficFromApp(state.app);

  return {
    deploymentId: ece?.deploymentId ?? null,
    deploymentName: ece?.deploymentName ?? 'ece-deployment',
    region: ece?.region ?? null,
    endpoint: ece?.elasticsearch?.endpoint ?? null,
    healthy,
    degraded,
    apiError,
    phase: ece?.phase ?? (planStatus === 'failed' ? 'failed' : planStatus === 'succeeded' ? 'done' : 'plan-steps'),
    hopKind,
    currentVersion,
    targetVersion,
    previousVersion,
    kibanaVersion: ece?.kibanaVersion ?? ece?.kibana?.currentVersion ?? null,
    kibanaTargetVersion: ece?.kibanaTargetVersion ?? ece?.kibana?.targetVersion ?? null,
    planStatus,
    planAttemptId: ece?.planAttemptId ?? failedPlan?.attemptId ?? null,
    elapsedMs,
    zoneCount,
    zones,
    steps,
    history: ece?.history ?? [],
    failedPlan,
    traffic,
    elasticsearch: ece?.elasticsearch ?? null,
    kibana: ece?.kibana ?? null,
  };
}

/** Focus actor for the request rail when following ECE plan steps (with or without FlowEvents). */
export function focusEceActor(state: FlowState, run: RunState | null, events: readonly FlowEvent[]): { actor: Actor; from: Actor | null; key: string; label: string } | null {
  const ece = state.ece;
  if (ece && ece.planStatus === 'running') {
    const runningIdx = ece.steps.findIndex((s) => s.status === 'running');
    if (runningIdx >= 0) {
      const cur = ece.steps[runningIdx];
      const meta = eceStepMeta(cur.id, cur.resource, cur.label, cur.known);
      let from: Actor | null = null;
      for (let i = runningIdx - 1; i >= 0; i--) {
        if (ece.steps[i].actor !== cur.actor) {
          from = ece.steps[i].actor;
          break;
        }
      }
      if (!from && cur.actor === 'ece-api') from = 'engineer';
      return { actor: cur.actor, from, key: `${ece.planAttemptId ?? 'plan'}:${cur.id}`, label: meta.label };
    }
    if (ece.phase === 'submit-plan' || ece.phase === 'preflight') {
      return { actor: 'ece-api', from: 'engineer', key: `${ece.planAttemptId ?? 'plan'}:${ece.phase}`, label: 'Submitting deployment plan' };
    }
  }
  if (!run || run.status !== 'running') return null;
  const seen: { actor: Actor; key: string; label: string }[] = [];
  for (let i = 0; i < events.length; i++) {
    const e = events[i];
    const act = normalizeEceActor(e.actor);
    if (e.run_id !== run.id || !act) continue;
    if (e.type === 'step.start' || e.type === 'note') {
      seen.push({ actor: act, key: `${e.seq ?? i}:${e.ts}`, label: e.type === 'note' ? (e.detail ?? '') : (e.title ?? e.step ?? '') });
    }
  }
  if (seen.length > 0) {
    const last = seen[seen.length - 1];
    let from: Actor | null = null;
    for (let i = seen.length - 2; i >= 0; i--) {
      if (seen[i].actor !== last.actor) {
        from = seen[i].actor;
        break;
      }
    }
    if (!from && last.actor === 'ece-api') from = 'engineer';
    return { actor: last.actor, from, key: last.key, label: last.label };
  }
  return null;
}

/** Observed per-component changes between two ECE frames, for hover timelines. */
export function diffEceStates(prev: FlowState | null, next: FlowState, ts: string): { ts: string; component: string; label: string; tone: 'neutral' | 'info' | 'ok' | 'warn' | 'bad' }[] {
  const out: { ts: string; component: string; label: string; tone: 'neutral' | 'info' | 'ok' | 'warn' | 'bad' }[] = [];
  const a = prev?.ece;
  const b = next.ece;
  if (!a || !b) return out;
  if (a.planStatus !== b.planStatus) {
    out.push({
      ts,
      component: 'ece:api',
      label: `Plan status ${a.planStatus} → ${b.planStatus}`,
      tone: b.planStatus === 'failed' ? 'bad' : b.planStatus === 'succeeded' ? 'ok' : 'info',
    });
  }
  if (a.currentVersion !== b.currentVersion && b.currentVersion) {
    out.push({ ts, component: 'ece:es', label: `Live version ${a.currentVersion ?? '?'} → ${b.currentVersion}`, tone: 'ok' });
  }
  if (a.kibanaVersion !== b.kibanaVersion && b.kibanaVersion) {
    out.push({ ts, component: 'ece:kb', label: `Kibana version ${a.kibanaVersion ?? '?'} → ${b.kibanaVersion}`, tone: 'ok' });
  }
  for (const z of b.zones) {
    const oz = a.zones.find((x) => x.zone === z.zone);
    if (!oz) continue;
    if (oz.healthy !== z.healthy) {
      out.push({ ts, component: `ece:zone:${z.zone}`, label: `${z.zone} ${z.healthy ? 'healthy' : 'unhealthy'}`, tone: z.healthy ? 'ok' : 'warn' });
    }
    if (oz.instances.length !== z.instances.length) {
      out.push({
        ts,
        component: `ece:zone:${z.zone}`,
        label: `${z.zone} instances ${oz.instances.length} → ${z.instances.length}`,
        tone: 'info',
      });
    }
  }
  return out;
}
