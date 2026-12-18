import { expect, type Frame, type Page } from '@playwright/test';
import { PageActions } from '@rasm/testing/playwright/extension/page-actions';
import { Origins } from '@rasm/testing/playwright/origins';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const decodeMonolith = Schema.decodeUnknownSync(Schema.Struct({ backgroundColor: Schema.String, backdropFilter: Schema.String, borderStyle: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = Origins.test.extend<{
    readonly openSite: (url: string, title: string) => Promise<Page>;
    readonly waitOverlay: (page: Page) => Promise<Frame>;
    readonly actionPopup: () => Promise<string>;
    readonly openOverlay: (page: Page, trigger?: 'command' | 'action') => Promise<Frame>;
    readonly openPopup: (page: Page) => Promise<Page>;
    readonly waitClosed: (page: Page) => Promise<void>;
    readonly dismissOverlay: (page: Page) => Promise<void>;
    readonly activeTabUrl: () => Promise<string | undefined>;
    readonly monolith: (page: Page) => Promise<ReturnType<typeof decodeMonolith>>;
}>({
    openSite: ({ context }, use) =>
        use(async (url, title) => {
            await context.route(url, (route) => route.fulfill({ contentType: 'text/html; charset=utf-8', body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><body><main><h1>${title}</h1></main></body></html>` }));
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
    actionPopup: ({ extension }, use) =>
        use(async () => {
            const worker = await extension.liveWorker();
            return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => browser.action.getPopup({ tabId: tab?.id })));
        }),
    openOverlay: ({ extension, waitOverlay, actionPopup }, use) =>
        use(async (page, trigger = 'command') => {
            await (trigger === 'action'
                ? expect
                      .poll(actionPopup)
                      .toBe('')
                      .then(() => PageActions.act(extension, page))
                : PageActions.command(extension, 'cycle-forward', page));
            const frame = await waitOverlay(page);
            await expect(frame.locator('.query-input')).toBeFocused();
            return frame;
        }),
    openPopup: ({ extension, actionPopup }, use) =>
        use((page) =>
            expect
                .poll(actionPopup)
                .toBe(`chrome-extension://${extension.id}/popup.html`)
                .then(() => PageActions.popup(extension, page)),
        ),
    waitClosed: ({}, use) => use((page) => expect(page.locator('varaq-switcher')).toHaveCount(0)),
    dismissOverlay: ({ waitOverlay, waitClosed }, use) =>
        use(async (page) => {
            const panel = await waitOverlay(page);
            await panel.locator('.query-input').dispatchEvent('keydown', { key: 'Escape' });
            await waitClosed(page);
        }),
    activeTabUrl: ({ extension }, use) =>
        use(async () => {
            const worker = await extension.liveWorker();
            return worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.url));
        }),
    monolith: ({ extension }, use) =>
        use((page) =>
            PageActions.evaluate(
                extension,
                page,
                "(() => { const host = document.querySelector('varaq-switcher'); const popover = (host && browser.dom.openOrClosedShadowRoot(host))?.querySelector(':popover-open'); const style = popover && getComputedStyle(popover, '::before'); return style && { backgroundColor: style.backgroundColor, backdropFilter: style.backdropFilter, borderStyle: style.borderTopStyle }; })()",
            ).then(decodeMonolith),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
