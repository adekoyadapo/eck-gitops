// URL options, so a view can be linked to (and screenshotted) exactly:
//   ?mode=live|replay  &replay=<id>  &flow=<name>  &t=<ms or mm:ss>  &speed=4
//   &paused=1  &flyout=1  &hover=<component id>  &tech=<tab>
export interface Options {
  mode?: 'live' | 'replay';
  replay?: string;
  flow?: string;
  t?: number;
  speed?: number;
  paused?: boolean;
  flyout?: boolean;
  hover?: string;
  tech?: string;
}

function parseTime(v: string | null): number | undefined {
  if (!v) return undefined;
  const mmss = /^(\d+):(\d{1,2})$/.exec(v);
  if (mmss) return (Number(mmss[1]) * 60 + Number(mmss[2])) * 1000;
  const n = Number(v);
  return Number.isFinite(n) && n >= 0 ? n : undefined;
}

export function readOptions(search: string = typeof location !== 'undefined' ? location.search : ''): Options {
  const p = new URLSearchParams(search);
  const mode = p.get('mode');
  const speed = Number(p.get('speed'));
  return {
    mode: mode === 'live' || mode === 'replay' ? mode : undefined,
    replay: p.get('replay') ?? undefined,
    flow: p.get('flow') ?? undefined,
    t: parseTime(p.get('t')),
    speed: Number.isFinite(speed) && speed > 0 ? speed : undefined,
    paused: p.get('paused') === '1' || p.get('paused') === 'true',
    flyout: p.get('flyout') === '1',
    hover: p.get('hover') ?? undefined,
    tech: p.get('tech') ?? undefined,
  };
}

/**
 * Keeps the selected replay and flow in the address bar without adding history
 * entries. `mode` is read once from a link and then removed, so a reload goes
 * back to asking the bridge (contract §5) instead of pinning live or replay.
 */
export function writeOptions(o: { mode: 'live' | 'replay'; replay?: string | null; flow?: string | null }): void {
  if (typeof history === 'undefined') return;
  const p = new URLSearchParams(location.search);
  p.delete('mode');
  if (o.mode === 'replay' && o.replay) p.set('replay', o.replay);
  else p.delete('replay');
  if (o.mode === 'replay' && o.flow) p.set('flow', o.flow);
  else p.delete('flow');
  for (const k of ['t', 'paused', 'hover']) p.delete(k);
  const qs = p.toString();
  const next = `${location.pathname}${qs ? `?${qs}` : ''}${location.hash}`;
  if (next !== `${location.pathname}${location.search}${location.hash}`) history.replaceState(null, '', next);
}
