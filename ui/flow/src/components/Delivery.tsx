// How the change reaches the cluster: Argo CD sync waves on the GitOps flow,
// Helm releases and their history on the Helm flow, the saved sets of applied
// manifests on the kubectl flow. Rows are what the bridge
// reports; the wave descriptions explain this repo's chart (SOURCES.md).
import { useState } from 'react';
import type { ArgoResource, EceAttemptSummary, HelmRelease, KubectlRevision } from '../contract.ts';
import { defaultRelease, formatAgo, formatDuration, ms, releaseHistory, type Tone } from '../lib/derive.ts';
import { ECE_EXPLAIN } from '../lib/explain.ts';
import type { View } from '../view.ts';
import { StatusPill } from './bits.tsx';

/** What each wave of charts/eck-stack holds and checks. */
const WAVE_NOTES: Record<number, string> = {
  0: 'The sync-waves ConfigMap, and the PreSync job eck-stack-presync: its init containers pull the target images; it fails on red health or relocating shards (yellow only warns) and on a FAILED latest snapshot (a failed SLM run only warns), and blocks on critical deprecations only for a major upgrade.',
  10: 'Elasticsearch es01.',
  15: 'Elasticsearch es02, unchanged by an es01 upgrade.',
  20: 'Kibana and the ingress.',
  30: 'The PostSync job eck-stack-postsync: the API responds, green within the timeout, every node on the target version, an index and search smoke test, the index catalogue. Kibana not reaching the target version only prints a warning; it does not fail the sync.',
};

function resTone(r: ArgoResource): Tone {
  const phase = r.status === 'Hook' ? r.hookPhase : null;
  if (phase === 'Failed' || phase === 'Error' || r.health === 'Degraded' || r.health === 'Missing') return 'bad';
  if (phase === 'Running' || r.health === 'Progressing' || r.status === 'OutOfSync') return 'info';
  if (phase === 'Succeeded' || (r.status === 'Synced' && (r.health === 'Healthy' || r.health === null))) return 'ok';
  return 'neutral';
}

function waveTone(list: ArgoResource[]): Tone {
  const tones = list.map(resTone);
  if (tones.includes('bad')) return 'bad';
  if (tones.includes('info')) return 'info';
  if (tones.length && tones.every((t) => t === 'ok')) return 'ok';
  return 'neutral';
}

export function ArgoWaves({ view }: { view: View }) {
  const argo = view.state.argocd;
  if (!argo) return <p className="muted">Argo CD is not reported.</p>;
  const waves = new Map<number, ArgoResource[]>();
  for (const r of argo.resources) {
    const w = Number(r.syncWave ?? (r.status === 'Hook' ? 'NaN' : '0'));
    const key = Number.isFinite(w) ? w : Infinity;
    waves.set(key, [...(waves.get(key) ?? []), r]);
  }
  for (const w of Object.keys(WAVE_NOTES).map(Number)) if (!waves.has(w)) waves.set(w, []);
  const order = [...waves.keys()].sort((a, b) => a - b);
  const git = view.state.git;
  return (
    <div className="delivery">
      <p className="delivery-head">
        <b>{argo.app}</b> {argo.syncStatus} · {argo.healthStatus}
        {argo.operationPhase ? ` · operation ${argo.operationPhase}` : ''} · tracks <code>{argo.targetRevision}</code>
        {argo.revision ? (
          <>
            {' '}
            at <code>{argo.revision.slice(0, 8)}</code>
          </>
        ) : null}
      </p>
      {argo.operationMessage && <p className="muted small">{argo.operationMessage}</p>}
      <ol className="waves">
        {order.map((w) => {
          const list = waves.get(w) ?? [];
          return (
            <li key={w} className="wave" data-tone={waveTone(list)}>
              <span className="wave-num">{Number.isFinite(w) ? `wave ${w}` : 'wave not reported'}</span>
              <div className="wave-body">
                {list.length === 0 ? (
                  <span className="muted small">No resource reported in this wave.</span>
                ) : (
                  <ul className="wave-res">
                    {list.map((r) => (
                      <li key={`${r.kind}/${r.name}`} data-tone={resTone(r)}>
                        <span>
                          {r.kind}/<code>{r.name}</code>
                        </span>
                        <span className="muted">
                          {' · '}{r.status === 'Hook' && r.hookPhase ? `hook ${r.hookPhase}` : `${r.status}${r.health ? ` · ${r.health}` : ''}`}
                        </span>
                      </li>
                    ))}
                  </ul>
                )}
                {WAVE_NOTES[w] && <small className="wave-note">{WAVE_NOTES[w]}</small>}
              </div>
            </li>
          );
        })}
      </ol>
      <p className="muted small">Argo CD applies lower waves first and waits for each to be healthy before the next; PostSync hooks run once everything is synced and healthy.</p>
      {git && (
        <p className="small">
          Git: Argo CD tracks <code>{git.targetRevision}</code>
          {git.scratchBranches.length > 0 && <> · scratch branches {git.scratchBranches.map((b) => <code key={b}>{b}</code>)}</>}
        </p>
      )}
      <p className="muted small">
        The version change is one commit on a scratch branch, not a one-line edit: <code>bump-values</code> sets the top-level <code>version</code>, <code>elasticsearch.version</code>, <code>kibana.version</code> and <code>hooks.targetCluster</code> in <code>charts/eck-stack/values.yaml</code>.
      </p>
    </div>
  );
}

function releaseTone(r: HelmRelease): Tone {
  if (r.status === 'deployed') return 'ok';
  if (r.status === 'failed') return 'bad';
  if (r.status.startsWith('pending')) return 'info';
  return 'neutral';
}

export function HelmReleases({ view }: { view: View }) {
  const helm = view.state.helm;
  const releases = helm?.releases ?? [];
  const fallback = defaultRelease(helm);
  const [picked, setPicked] = useState<string | null>(null);
  const selected = picked && releases.some((r) => r.name === picked) ? picked : fallback;
  if (!helm) return <p className="muted">Helm is not reported.</p>;
  const history = releaseHistory(helm, selected);
  return (
    <div className="delivery">
      <table className="tbl helm-rel">
        <thead>
          <tr>
            <th>Release</th>
            <th>Chart</th>
            <th>App</th>
            <th>Rev</th>
            <th>Status</th>
          </tr>
        </thead>
        <tbody>
          {releases.map((r) => (
            <tr key={`${r.namespace}/${r.name}`} data-selected={r.name === selected || undefined}>
              <td>
                <button type="button" className="linkish" aria-pressed={r.name === selected} onClick={() => setPicked(r.name)}>
                  {r.name}
                </button>{' '}
                <span className="muted">{r.namespace}</span>
              </td>
              <td>{r.chart}</td>
              <td>{r.appVersion || '—'}</td>
              <td>{r.revision}</td>
              <td>
                <StatusPill tone={releaseTone(r)}>{r.status}</StatusPill>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <h3 className="tech-sub">
        History of <code>{selected ?? '—'}</code> <span className="muted">{history.length} revision{history.length === 1 ? '' : 's'}</span>
      </h3>
      {history.length === 0 ? (
        <p className="muted small">No history reported for this release.</p>
      ) : (
        <table className="tbl helm-hist">
          <tbody>
            {history.map((h) => (
              <tr key={h.revision}>
                <td>#{h.revision}</td>
                <td>{h.status}</td>
                <td>{h.chart}</td>
                <td className="muted">{h.description}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </div>
  );
}

function revisionTone(r: KubectlRevision): Tone {
  if (r.result === 'rejected') return 'bad';
  if (r.result === 'removed') return 'neutral';
  return r.healthy ? 'ok' : 'info';
}

/** "healthy" is a revision that was seen green afterwards; only those are rollback targets. */
function revisionLabel(r: KubectlRevision): string {
  return r.result === 'applied' && r.healthy ? 'healthy' : r.result;
}

export function AppliedManifests({ view }: { view: View }) {
  const kubectl = view.state.kubectl;
  if (!kubectl) return <p className="muted">The applied manifests are not reported.</p>;
  const rows = kubectl.applied;
  return (
    <div className="delivery">
      <p className="delivery-head">
        {kubectl.current === null ? (
          <>No stack manifests are applied.</>
        ) : (
          <>
            The cluster holds <b>revision {kubectl.current}</b>
          </>
        )}{' '}
        <span className="muted">
          · {rows.length} appl{rows.length === 1 ? 'y' : 'ies'} recorded in <code>{kubectl.dir}/</code>
        </span>
      </p>
      {rows.length === 0 ? (
        <p className="muted small">No apply has been recorded yet.</p>
      ) : (
        <ol className="revs" aria-label="Applied revisions, oldest first">
          {rows.map((r) => {
            const at = ms(r.appliedAt);
            return (
              <li key={r.revision} data-current={r.revision === kubectl.current || undefined}>
                <div className="rev-head">
                  <b>#{r.revision}</b>
                  <StatusPill tone={revisionTone(r)} title={r.healthy ? 'Seen healthy afterwards: make kubectl-rollback may return to it' : undefined}>
                    {revisionLabel(r)}
                  </StatusPill>
                  {r.revision === kubectl.current && <span className="rev-current">in the cluster</span>}
                  <time dateTime={r.appliedAt} title={r.appliedAt}>
                    {at === null ? r.appliedAt : formatAgo(view.now - at)}
                  </time>
                </div>
                <div className="rev-versions">
                  Elasticsearch <code>{r.elasticsearch || '—'}</code> · Kibana <code>{r.kibana || 'left out'}</code>
                </div>
                {r.description && <div className="rev-why">{r.description}</div>}
              </li>
            );
          })}
        </ol>
      )}
      <p className="muted small">
        kubectl keeps no history of what it applied. Each <code>kubectl apply</code> of the stack manifests is therefore saved as a numbered copy; a
        rollback is <code>kubectl apply</code> of an earlier copy, recorded as a new revision. An upgrade is two applies: Elasticsearch first, Kibana once
        every node runs the new version.
      </p>
    </div>
  );
}

function attemptTone(a: EceAttemptSummary): Tone {
  if (a.status === 'failed') return 'bad';
  if (a.status === 'rolled-back') return 'warn';
  return a.healthy ? 'ok' : 'info';
}

export function EcePlanAttempts({ view }: { view: View }) {
  const ece = view.state.ece;
  if (!ece) return <p className="muted">ECE deployment state is not reported.</p>;
  const history = ece.history;
  return (
    <div className="delivery">
      <p className="delivery-head">
        {ece.planAttemptId ? (
          <>
            Current plan attempt <code>{ece.planAttemptId}</code> · <b>{ece.planStatus}</b>
          </>
        ) : (
          <>
            Plan status: <b>{ece.planStatus}</b>
          </>
        )}{' '}
        <span className="muted">· {history.length} recorded attempt{history.length === 1 ? '' : 's'}</span>
      </p>
      {ece.failedAttempt && (
        <p className="small" data-tone="bad">
          Failed attempt <code>{ece.failedAttempt.attemptId ?? 'pending'}</code>: {ece.failedAttempt.error}
          {ece.failedAttempt.stayedOnPreviousVersion && ece.failedAttempt.previousVersion
            ? ` — live deployment stayed on ${ece.failedAttempt.previousVersion}.`
            : ''}
        </p>
      )}
      {history.length === 0 ? (
        <p className="muted small">No completed plan attempts in history yet.</p>
      ) : (
        <ol className="revs" aria-label="ECE plan attempts">
          {history.map((a) => {
            const at = ms(a.endedAt ?? a.startedAt);
            return (
              <li key={a.attemptId} data-current={a.attemptId === ece.planAttemptId || undefined}>
                <div className="rev-head">
                  <code>{a.attemptId.slice(0, 12)}</code>
                  <StatusPill tone={attemptTone(a)}>{a.status}</StatusPill>
                  {a.version && <span>version <code>{a.version}</code></span>}
                  {a.durationMs !== null && <span className="muted">{formatDuration(a.durationMs)}</span>}
                  {at !== null && (
                    <time dateTime={a.endedAt ?? a.startedAt ?? undefined}>
                      {formatAgo(view.now - at)}
                    </time>
                  )}
                </div>
                {a.error && <div className="rev-why">{a.error}</div>}
              </li>
            );
          })}
        </ol>
      )}
      <p className="muted small">{ECE_EXPLAIN.planChange}</p>
    </div>
  );
}
