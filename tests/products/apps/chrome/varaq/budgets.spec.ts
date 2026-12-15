import { expect } from '@playwright/test';
import { Budgets } from '@rasm/testing/playwright/budgets';
import { it } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('keeps the host page layout stable during open, step, and dismiss', async ({ page, fixtures, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://cls-peer.example/', 'CLS Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    await Budgets.assertStableLayout(page, async () => {
        await openOverlay(page);
        await page.keyboard.press('ArrowRight');
        await dismissOverlay(page);
    });
});

it('animates only compositor properties while stepping cards', async ({ page, fixtures, openSite, openOverlay }) => {
    await openSite('https://anim-1.example/', 'Anim One');
    await openSite('https://anim-2.example/', 'Anim Two');
    await openSite('https://anim-3.example/', 'Anim Three');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    await expect.poll(() => panel.evaluate(() => document.getAnimations().length)).toBe(0);

    await Budgets.assertCompositorOnly(panel, () => page.keyboard.press('ArrowRight'));
});

it('leaks zero DOM nodes, frames, listeners, or unbounded heap across 20 cycles', async ({ page, fixtures, extension, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://leak-peer.example/', 'Leak Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    await Budgets.assertNoLeak(page, extension, {
        cycles: 20,
        step: async () => {
            const panel = await openOverlay(page);
            await panel.locator('.query-input').press('ArrowRight');
            await dismissOverlay(page);
        },
    });
});

it('keeps monolith backdrop and iframe aligned within 1px across 100%, 150%, and 200% zoom', async ({ page, fixtures, extension, openSite, openOverlay }) => {
    await openSite('https://zoom-peer.example/', 'Zoom Peer');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    await openOverlay(page, 'action');
    await Budgets.assertZoomAlignment(page, extension, [1, 1.5, 2]);
});
