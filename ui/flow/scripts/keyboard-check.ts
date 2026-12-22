// Keyboard and motion checks on the built app (dist/) that unit tests cannot reach:
// the production flyout traps focus and gives it back, Escape closes it, the
// timeline markers are one tab stop that seeks, and reduced motion starts paused.
//
//   npm run build && npm run check:keyboard
import type { AddressInfo } from 'node:net';
import { join } from 'node:path';
import { chromium } from 'playwright';
import { startServer } from './lib/serve.ts';
const srv = await startServer({ root: join(import.meta.dirname, '..', 'dist'), port: 0 });
const port = (srv.address() as AddressInfo).port;
const b = await chromium.launch({ channel: 'chrome', headless: true });
const out: Record<string, unknown> = {};
{
  const ctx = await b.newContext({ viewport: { width: 1280, height: 800 }, reducedMotion: 'no-preference' });
  const p = await ctx.newPage();
  await p.goto(`http://127.0.0.1:${port}/?mode=replay&replay=gitops-patch-8.19.5-8.19.26&t=200000&paused=1`);
  await p.waitForSelector('.main');
  const opener = p.getByRole('button', { name: /Production view/ });
  await opener.focus();
  await p.keyboard.press('Enter');
  await p.waitForSelector('.flyout');
  out.focusOnOpen = await p.evaluate(() => document.activeElement?.getAttribute('aria-label') ?? document.activeElement?.textContent?.trim().slice(0, 30));
  let inside = true;
  for (let i = 0; i < 25; i++) {
    await p.keyboard.press(i % 3 === 2 ? 'Shift+Tab' : 'Tab');
    inside &&= await p.evaluate(() => !!document.activeElement?.closest('.flyout'));
  }
  out.trapHolds = inside;
  await p.keyboard.press('Escape');
  await p.waitForTimeout(400);
  out.flyoutClosed = (await p.locator('.flyout').count()) === 0;
  out.focusRestored = await p.evaluate(() => document.activeElement?.textContent?.includes('Production view') ?? false);
  // Markers: one tab stop, arrows move, Enter seeks.
  out.markerTabStops = await p.locator('.markers [tabindex="0"]').count();
  await p.locator('.markers [tabindex="0"]').focus();
  const t0 = await p.textContent('.transport-time b');
  await p.keyboard.press('ArrowRight');
  await p.keyboard.press('Enter');
  await p.waitForTimeout(300);
  out.markerSeek = `${t0} -> ${await p.textContent('.transport-time b')}`;
  // Step title seeks.
  await p.locator('.step-seek').first().click();
  await p.waitForTimeout(300);
  out.stepSeek = await p.textContent('.transport-time b');
  await ctx.close();
}
{
  const ctx = await b.newContext({ viewport: { width: 1280, height: 800 }, reducedMotion: 'reduce' });
  const p = await ctx.newPage();
  await p.goto(`http://127.0.0.1:${port}/?mode=replay&replay=gitops-patch-8.19.5-8.19.26`);
  await p.waitForSelector('.transport-time b');
  const a = await p.textContent('.transport-time b');
  await p.waitForTimeout(2500);
  out.reducedMotionPaused = a === (await p.textContent('.transport-time b'));
  await ctx.close();
}
console.log(JSON.stringify(out, null, 1));
const [from, to] = String(out.markerSeek).split(' -> ');
const ok = out.focusOnOpen === 'Close production view' && out.trapHolds && out.flyoutClosed && out.focusRestored && out.markerTabStops === 1 && from !== to && out.stepSeek === '0:00' && out.reducedMotionPaused;
console.log(ok ? 'keyboard: OK' : 'keyboard: FAILED');
if (!ok) process.exitCode = 1;
await b.close();
srv.close();
