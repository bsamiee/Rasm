import { expect } from '@playwright/test';
import { Budgets } from '@rasm/testing/playwright/budgets';
import { it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLD_BUDGET_MS = 5000;
const WARM_BUDGET_MS = 2000;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('incurs zero cumulative layout shift on the host page during open, step, and dismiss', async ({ page, fixtures, openSite, openOverlay, waitClosed }) => {
    await openSite('https://cls-peer.example/', 'CLS Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    await Budgets.assertZeroCls(page, async () => {
        await openOverlay(page);
        await page.keyboard.press('ArrowRight');
        await page.keyboard.press('Escape');
        await waitClosed(page);
    });
});

it('animates only compositor properties while stepping cards', async ({ page, context, fixtures, openSite, openOverlay }) => {
    await openSite('https://anim-1.example/', 'Anim One');
    await openSite('https://anim-2.example/', 'Anim Two');
    await openSite('https://anim-3.example/', 'Anim Three');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    await expect.poll(() => panel.evaluate(() => document.getAnimations().length)).toBe(0);

    const session = await context.newCDPSession(panel);
    await session.send('Animation.setPlaybackRate', { playbackRate: 0.05 });
    await page.keyboard.press('ArrowRight');
    await expect.poll(() => panel.evaluate(() => document.getAnimations().length)).toBeGreaterThan(0);

    await Budgets.assertCompositorOnly(panel);
    await session.send('Animation.setPlaybackRate', { playbackRate: 1 });
    await session.detach();
});

it('leaks zero DOM nodes, frames, listeners, or unbounded heap across 20 cycles', async ({ page, fixtures, extension, openSite }) => {
    await openSite('https://leak-peer.example/', 'Leak Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    await Budgets.assertNoLeak(page, extension, { cycles: 20, command: 'cycle-forward' });
});

it('keeps monolith backdrop and iframe aligned within 1px across 100%, 150%, and 200% zoom', async ({ page, fixtures, extension, openSite, openOverlay }) => {
    await openSite('https://zoom-peer.example/', 'Zoom Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    await openOverlay(page, 'action');
    await Budgets.assertZoomAlignment(page, extension, [1, 1.5, 2]);
});

it('opens within cold and warm latency ceilings', async ({ page, fixtures, extension, openSite, openOverlay, waitClosed }) => {
    await openSite('https://latency-peer.example/', 'Latency Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();
    await extension.stop(page);

    const coldStart = performance.now();
    await openOverlay(page, 'action');
    const coldMs = performance.now() - coldStart;
    await page.keyboard.press('Escape');
    await waitClosed(page);

    const warmStart = performance.now();
    await openOverlay(page, 'action');
    const warmMs = performance.now() - warmStart;
    await page.keyboard.press('Escape');
    await waitClosed(page);

    expect(coldMs, `cold open took ${Math.round(coldMs)}ms`).toBeLessThan(COLD_BUDGET_MS);
    expect(warmMs, `warm open took ${Math.round(warmMs)}ms`).toBeLessThan(WARM_BUDGET_MS);
});
