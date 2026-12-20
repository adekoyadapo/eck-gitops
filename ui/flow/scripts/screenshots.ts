// Screenshots of the built app (dist/) with a headless browser.
//
//   npm run build && npm run screenshots
//
// Replay shots are served by a plain static server with no bridge, and every
// request that is not to that server is blocked and reported, so the run also
// proves the app works offline. The live shot uses mock-live.
import { existsSync, mkdirSync, readFileSync } from 'node:fs';
import type { AddressInfo } from 'node:net';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { chromium, type Browser, type Page } from 'playwright';
import type { Replay } from '../src/contract.ts';
import { parseReplay } from '../src/lib/parse.ts';
import { startServer } from './lib/serve.ts';
import { startMockLive } from './mock-live.ts';

const here = dirname(fileURLToPath(import.meta.url));
const ROOT = join(here, '..');
const DIST = join(ROOT, 'dist');
const OUT = join(ROOT, 'screenshots');
const VIEWPORTS = [
  { width: 1280, height: 800 },
  { width: 1440, height: 900 },
  { width: 1920, height: 1080 },
];

function replay(id: string): Replay {
  const r = parseReplay(JSON.parse(readFileSync(join(ROOT, 'src', 'replays', `${id}.json`), 'utf8')));
  if (!r) throw new Error(`bad replay ${id}`);
  return r;
}

/** First frame time where `pred` holds. */
function firstFrame(r: Replay, pred: (s: Replay['frames'][number]['state']) => boolean): number {
  const f = r.frames.find((x) => pred(x.state));
  if (!f) throw new Error(`${r.meta.id}: no frame matches`);
  return f.t;
}

const nodesOf = (s: Replay['frames'][number]['state']) => s.elasticsearch.flatMap((e) => e.nodeSets.flatMap((n) => n.nodes));

interface Shot {
  name: string;
  query: string;
  live?: boolean;
  wait?: string;
}

async function launch(): Promise<Browser> {
  try {
    return await chromium.launch({ channel: 'chrome', headless: true });
  } catch {
    return await chromium.launch({ headless: true });
  }
}

async function main() {
  if (!existsSync(join(DIST, 'index.html'))) throw new Error('dist/ is missing: run npm run build first');
  mkdirSync(OUT, { recursive: true });

  const gitops = replay('gitops-patch-8.19.5-8.19.26');
  const helm = replay('helm-scenario-app-stopped');
  const major = replay('helm-major-8.19.26-9.4.10');
  const badTag = replay('helm-scenario-bad-tag');
  const failedPatch = replay('helm-patch-8.19.5-8.19.26-recorded');
  const crash = replay('helm-hypothetical-mid-roll-crash');

  // GitOps: es01-default-1 pulling while default-2 has rejoined.
  const tGitops = firstFrame(gitops, (s) => nodesOf(s).some((n) => n.name === 'es01-es-default-1' && n.lifecycle === 'pulling'));
  // Helm: all data nodes done, master-2 restarting: both groups on screen with mixed versions.
  const tHelm = firstFrame(helm, (s) => nodesOf(s).some((n) => n.name === 'es01-es-master-2' && n.lifecycle === 'starting'));
  const tHelmFlyout = firstFrame(helm, (s) => nodesOf(s).some((n) => n.name === 'es01-es-data-1' && n.lifecycle === 'pulling'));
  // Bad tag: data-2 cannot pull its image while the rest keeps serving.
  const tBad = firstFrame(badTag, (s) => nodesOf(s).some((n) => n.name === 'es01-es-data-2' && n.reason === 'ImagePullBackOff'));
  // Major: Kibana held while master-0 is the last old node.
  const tMajor = firstFrame(major, (s) => nodesOf(s).some((n) => n.name === 'es01-es-master-1' && n.lifecycle === 'starting'));
  // Hypothetical crash: data-0 in a crash loop.
  const tCrash = firstFrame(crash, (s) => nodesOf(s).some((n) => n.name === 'es01-es-data-0' && n.lifecycle === 'crashloop'));
  // Live: start the mock part-way into the major upgrade.
  const tLive = firstFrame(major, (s) => nodesOf(s).some((n) => n.name === 'es01-es-data-0' && n.lifecycle === 'pulling'));

  const shots: Shot[] = [
    { name: 'gitops-mid-upgrade', query: `mode=replay&replay=${gitops.meta.id}&t=${tGitops}&paused=1` },
    { name: 'helm-mid-upgrade', query: `mode=replay&replay=${helm.meta.id}&t=${tHelm}&paused=1` },
    { name: 'hover-es-node', query: `mode=replay&replay=${helm.meta.id}&t=${tHelm}&paused=1&hover=pod:es01-es-master-2`, wait: '.hc' },
    { name: 'bad-tag-image-pull', query: `mode=replay&replay=${badTag.meta.id}&t=${tBad}&paused=1` },
    { name: 'major-kibana-held', query: `mode=replay&replay=${major.meta.id}&t=${tMajor}&paused=1` },
    { name: 'hypothetical-crash', query: `mode=replay&replay=${crash.meta.id}&t=${tCrash}&paused=1` },
    { name: 'real-failed-patch', query: `mode=replay&replay=${failedPatch.meta.id}&t=${failedPatch.meta.durationMs}&paused=1` },
    { name: 'production-flyout', query: `mode=replay&replay=${helm.meta.id}&t=${tHelmFlyout}&paused=1&flyout=1`, wait: '.flyout' },
    { name: 'live-mock', query: '', live: true, wait: '.modebadge[data-mode="live"]' },
    { name: 'kubectl-slot', query: 'mode=replay&flow=kubectl' },
  ];

  const staticServer = await startServer({ root: DIST, port: 0 });
  const staticPort = (staticServer.address() as AddressInfo).port;
  const mock = await startMockLive({ replay: major.meta.id, port: 0, speed: 1, start: tLive, loop: true, idle: false, dist: DIST, quiet: true });
  const livePort = (mock.address() as AddressInfo).port;

  const browser = await launch();
  const blocked: string[] = [];
  const consoleErrors: string[] = [];
  const results: string[] = [];
  const layoutProblems: string[] = [];
  try {
    for (const vp of VIEWPORTS) {
      for (const shot of shots) {
        const ctx = await browser.newContext({ viewport: vp, deviceScaleFactor: 1, reducedMotion: 'no-preference' });
        const port = shot.live ? livePort : staticPort;
        await ctx.route('**/*', (route) => {
          const u = new URL(route.request().url());
          if (u.hostname === '127.0.0.1' && Number(u.port) === port) return route.continue();
          blocked.push(`${shot.name}: ${u.href}`);
          return route.abort();
        });
        const page: Page = await ctx.newPage();
        page.on('console', (m) => {
          if (m.type() === 'error' && !/api\/flow|404|Failed to load resource/.test(m.text())) consoleErrors.push(`${shot.name}: ${m.text()}`);
        });
        page.on('pageerror', (e) => consoleErrors.push(`${shot.name}: ${e.message}`));
        await page.goto(`http://127.0.0.1:${port}/?${shot.query}`, { waitUntil: 'networkidle' }).catch(() => page.goto(`http://127.0.0.1:${port}/?${shot.query}`));
        await page.waitForSelector(shot.wait ?? '.main, .slot-flow', { timeout: 15000 });
        await page.evaluate(() => document.fonts.ready);
        await page.waitForTimeout(shot.live ? 3500 : 1200);
        // Everything needed to follow the upgrade fits the window, and the Pod that is changing is in view.
        const fit = await page.evaluate(() => {
          const over = document.documentElement.scrollHeight - innerHeight;
          const active = document.querySelector<HTMLElement>('.node[data-active]');
          const r = active?.getBoundingClientRect();
          const scroller = active?.closest<HTMLElement>('.clusters, .stage, .cluster-view');
          const sr = scroller?.getBoundingClientRect();
          const visible = !r || (r.top >= (sr?.top ?? 0) - 1 && r.bottom <= Math.min(innerHeight, sr?.bottom ?? innerHeight) + 1);
          const grid = document.querySelector<HTMLElement>('.cluster-grid');
          const clipped = grid ? grid.scrollHeight - grid.clientHeight : 0;
          return { over, visible, clipped };
        });
        if (fit.clipped > 1) layoutProblems.push(`${shot.name} ${vp.width}x${vp.height}: cluster view needs ${fit.clipped}px more`);
        if (fit.over > 1) layoutProblems.push(`${shot.name} ${vp.width}x${vp.height}: page scrolls by ${fit.over}px`);
        if (!fit.visible) layoutProblems.push(`${shot.name} ${vp.width}x${vp.height}: active Pod outside the view`);
        const file = join(OUT, `${shot.name}-${vp.width}x${vp.height}.png`);
        await page.screenshot({ path: file });
        results.push(file);
        await ctx.close();
      }
    }
    // Playback smoke test: with no bridge, the app falls back to a replay on its own and plays it.
    {
      const ctx = await browser.newContext({ viewport: VIEWPORTS[0] });
      await ctx.route('**/*', (route) => {
        const u = new URL(route.request().url());
        if (u.hostname === '127.0.0.1' && Number(u.port) === staticPort) return route.continue();
        blocked.push(`smoke: ${u.href}`);
        return route.abort();
      });
      const page = await ctx.newPage();
      page.on('pageerror', (e) => consoleErrors.push(`smoke: ${e.message}`));
      await page.goto(`http://127.0.0.1:${staticPort}/?speed=16`);
      await page.waitForSelector('.transport-time b', { timeout: 15000 });
      const badge = await page.textContent('.modebadge');
      const t0 = await page.textContent('.transport-time b');
      await page.waitForTimeout(2500);
      const t1 = await page.textContent('.transport-time b');
      const steps = await page.locator('.step[data-status="ok"], .step[data-status="running"]').count();
      const advanced = t0 !== t1;
      console.log(`smoke: auto-selected replay (badge "${badge?.trim()}"), clock ${t0} -> ${t1}, ${steps} steps started: ${advanced ? 'OK' : 'NOT ADVANCING'}`);
      if (!advanced) process.exitCode = 1;
      await ctx.close();
    }
  } finally {
    await browser.close();
    staticServer.close();
    mock.close();
    mock.closeAllConnections();
  }
  for (const r of results) console.log(`wrote ${r.replace(`${ROOT}/`, '')}`);
  console.log(blocked.length ? `BLOCKED external requests:\n  ${blocked.join('\n  ')}` : 'offline: no request left the local server');
  console.log(layoutProblems.length ? `LAYOUT problems:\n  ${layoutProblems.join('\n  ')}` : 'layout: no page scroll, active Pod in view in every shot');
  if (layoutProblems.length) process.exitCode = 1;
  if (consoleErrors.length) {
    console.log(`console errors:\n  ${consoleErrors.join('\n  ')}`);
    process.exitCode = 1;
  }
}

main().catch((err: unknown) => {
  console.error(err);
  process.exit(1);
});
