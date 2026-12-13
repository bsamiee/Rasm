import { expect, type Frame, type Page } from '@playwright/test';
import { FixtureServer } from '@rasm/testing/playwright/fixture-server';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const decodeMonolith = Schema.decodeUnknownSync(
    Schema.Struct({
        backgroundColor: Schema.String,
        backdropFilter: Schema.String,
        borderStyle: Schema.String,
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = FixtureServer.test.extend<{
    readonly openSite: (url: string, title: string) => Promise<Page>;
    readonly waitOverlay: (page: Page) => Promise<Frame>;
    readonly openOverlay: (page: Page, trigger?: 'command' | 'action') => Promise<Frame>;
    readonly waitClosed: (page: Page) => Promise<void>;
    readonly dismissOverlay: (page: Page) => Promise<void>;
    readonly activeTabUrl: () => Promise<string | undefined>;
    readonly monolith: (page: Page) => Promise<ReturnType<typeof decodeMonolith>>;
}>({
    openSite: ({ context }, use) =>
        use(async (url, title) => {
            await context.route(url, (route) =>
                route.fulfill({
                    contentType: 'text/html; charset=utf-8',
                    body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><body><main><h1>${title}</h1></main></body></html>`,
                }),
            );
            const tab = await context.newPage();
            await tab.goto(url);
            await tab.bringToFront();
            return tab;
        }),
    waitOverlay: ({ extension }, use) =>
        use(async (page) => {
            const isSwitcher = (frame: Frame) => frame.url().startsWith(`chrome-extension://${extension.id}/switcher/page.html`);
            const frame = page.frames().find(isSwitcher) ?? (await page.waitForEvent('framenavigated', isSwitcher));
            await expect(frame.locator('.monolith')).toHaveAttribute('data-ready', 'true');
            return frame;
        }),
    openOverlay: ({ extension, waitOverlay }, use) =>
        use(async (page, trigger = 'command') => {
            await (trigger === 'action' ? extension.act(page) : extension.command('cycle-forward', page));
            const frame = await waitOverlay(page);
            await expect.poll(() => frame.evaluate(() => document.hasFocus())).toBe(true);
            return frame;
        }),
    waitClosed: ({}, use) => use((page) => expect(page.locator('varaq-switcher')).toHaveCount(0)),
    dismissOverlay: ({ waitClosed }, use) =>
        use(async (page) => {
            await expect(page.locator('varaq-switcher')).toBeAttached();
            const closed = waitClosed(page);
            try {
                await Promise.race([closed, page.keyboard.down('Escape').then(() => closed)]);
            } finally {
                await page.keyboard.up('Escape');
            }
        }),
    activeTabUrl: ({ extension }, use) =>
        use(async () => {
            const worker = await extension.liveWorker();
            return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url));
        }),
    monolith: ({ extension }, use) =>
        use((page) =>
            extension
                .evaluate(
                    page,
                    "(() => { const host = document.querySelector('varaq-switcher'); const popover = (host && browser.dom.openOrClosedShadowRoot(host))?.querySelector(':popover-open'); const style = popover && getComputedStyle(popover, '::before'); return style && { backgroundColor: style.backgroundColor, backdropFilter: style.backdropFilter, borderStyle: style.borderTopStyle }; })()",
                )
                .then(decodeMonolith),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
