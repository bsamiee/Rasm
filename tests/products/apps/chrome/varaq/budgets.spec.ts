import { expect } from '@playwright/test';
import { PageMetrics } from '@rasm/testing/playwright/page-metrics';
import { it } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('keeps the host page layout stable during open, step, and dismiss', async ({ page, origins, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://cls-peer.example/', 'CLS Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    await PageMetrics.assertStableLayout(page, async () => {
        await openOverlay(page);
        await page.keyboard.press('ArrowRight');
        await dismissOverlay(page);
    });
});

it('animates only compositor properties while stepping cards', async ({ page, origins, openSite, openOverlay }) => {
    await openSite('https://anim-1.example/', 'Anim One');
    await openSite('https://anim-2.example/', 'Anim Two');
    await openSite('https://anim-3.example/', 'Anim Three');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    await expect.poll(() => panel.evaluate(() => document.getAnimations().length)).toBe(0);

    await PageMetrics.assertCompositorOnly(panel, () => page.keyboard.press('ArrowRight'));
});

it('leaks zero DOM nodes, frames, listeners, or unbounded heap across 20 cycles', async ({ page, origins, extension, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://leak-peer.example/', 'Leak Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    await PageMetrics.assertNoLeak(page, extension, {
        cycles: 20,
        warmup: 2,
        limits: { heapBytes: 3 * 1024 * 1024, listeners: 4, nodes: 4 },
        step: async () => {
            const panel = await openOverlay(page);
            await panel.locator('.query-input').press('ArrowRight');
            await dismissOverlay(page);
        },
    });
});

it('keeps monolith backdrop and iframe aligned within 1px across 100%, 150%, and 200% zoom', async ({ page, origins, extension, openSite, openOverlay }) => {
    await openSite('https://zoom-peer.example/', 'Zoom Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    await openOverlay(page, 'action');
    await PageMetrics.assertZoomAlignment(page, extension, { zooms: [1, 1.5, 2], tolerance: 1 });
});
