import type { Page } from '@playwright/test';
import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readAction = (page: Page, url: string) =>
    page.evaluate(async (address) => {
        const tabId = await globalThis.window.modules.findTab(address);
        const { action } = browser;
        const [badge, title, background, text, isEnabled] = await Promise.all([action.getBadgeText({ tabId }), action.getTitle({ tabId }), action.getBadgeBackgroundColor({ tabId }), action.getBadgeTextColor({ tabId }), action.isEnabled(tabId)]);
        return { badge, title, background, text, isEnabled };
    }, url);

// --- [TESTS] ---------------------------------------------------------------------------

it('changes in one tab what its value states, and nothing else there or in other tabs', async ({ page, website }) => {
    const before = await readAction(page, website.url());
    const other = await readAction(page, page.url());

    await page.evaluate(async (url) => {
        const { Effect, ExtensionAction, findTab } = globalThis.window.modules;
        await Effect.runPromise(new ExtensionAction({ badge: '✕', colors: { background: '#aa3322', text: '#ffffff' } }).show(await findTab(url)));
    }, website.url());

    await expect(readAction(page, website.url())).resolves.toStrictEqual({ ...before, badge: '✕', background: [170, 51, 34, 255], text: [255, 255, 255, 255] });
    await expect(readAction(page, page.url())).resolves.toStrictEqual(other);
});

it.for([
    { input: { count: 0 }, badge: '' },
    { input: { count: 1 }, badge: '1' },
    { input: { count: 999 }, badge: '999' },
    { input: { count: 1000 }, badge: '999+' },
    { input: { count: 10, limit: 9 }, badge: '9+' },
])('badges $input as "$badge"', async ({ input, badge }, { page, website }) => {
    await page.evaluate(
        async ({ url, value }) => {
            const { Effect, ExtensionAction, findTab } = globalThis.window.modules;
            await Effect.runPromise(new ExtensionAction({ badge: value }).show(await findTab(url)));
        },
        { url: website.url(), value: input },
    );

    await expect(readAction(page, website.url())).resolves.toMatchObject({ badge });
});

it.for([
    { last: 'Click', earlier: 'Popup', opened: { title: 'pressed', contexts: [] } },
    { last: 'Click', earlier: 'SidePanel', opened: { title: 'pressed', contexts: [] } },
    { last: 'Popup', earlier: 'SidePanel', opened: { title: 'waiting', contexts: ['POPUP'] } },
    { last: 'SidePanel', earlier: 'Popup', opened: { title: 'waiting', contexts: ['SIDE_PANEL'] } },
    { last: 'SidePanel', earlier: 'Click', opened: { title: 'waiting', contexts: ['SIDE_PANEL'] } },
] as const)('opens its $last in a tab where a press opened its $earlier before', async ({ last, earlier, opened }, { page, pressToolbar, website }) => {
    await page.evaluate(
        async ({ url, tags }) => {
            const { Effect, ExtensionAction, findTab } = globalThis.window.modules;
            const tabId = await findTab(url);
            await Effect.runPromise(Effect.forEach(tags, (_tag) => new ExtensionAction({ opens: { _tag, path: 'options.html' } }).show(tabId), { discard: true }));
            Object.assign(document, { title: 'waiting' });
            browser.action.onClicked.addListener(() => {
                Object.assign(document, { title: 'pressed' });
            });
        },
        { url: website.url(), tags: [earlier, last] },
    );

    await pressToolbar(website);

    await expect
        .poll(() =>
            page.evaluate(async () => {
                const contexts = await browser.runtime.getContexts({ contextTypes: ['POPUP', 'SIDE_PANEL'] });
                return { title: document.title, contexts: contexts.map(({ contextType }) => contextType) };
            }),
        )
        .toStrictEqual(opened);
});

it('opens a page as the popup of a tab without a press', async ({ page, website }) => {
    await website.bringToFront();
    await page.evaluate(async (url) => {
        const { Effect, ExtensionAction } = globalThis.window.modules;
        const [tab] = await browser.tabs.query({ url });
        await (tab === undefined ? undefined : Effect.runPromise(ExtensionAction.openPopup('options.html', tab)));
    }, website.url());

    await expect.poll(() => page.evaluate(() => browser.runtime.getContexts({ contextTypes: ['POPUP'] }).then((popups) => popups.map(({ documentUrl }) => documentUrl)))).toStrictEqual([page.url()]);
});

it('tells whether it is on the toolbar, at first and after each change', async ({ chrome, page }) => {
    const isPinned = await page.evaluate(async () => {
        const { Effect, ExtensionAction, Stream } = globalThis.window.modules;
        Object.assign(document, { title: 'pinned:' });
        ExtensionAction.isPinned.pipe(
            Stream.runForEach((pinned) => Effect.sync(() => Object.assign(document, { title: `${document.title} ${String(pinned)}` }))),
            Effect.runFork,
        );
        const { isOnToolbar } = await browser.action.getUserSettings();
        return isOnToolbar;
    });

    await expect.poll(() => page.title()).toBe(`pinned: ${String(isPinned)}`);

    await using settings = await chrome.context.newPage();
    await settings.goto('chrome://extensions');

    await settings.evaluate(`chrome.developerPrivate.updateExtensionConfiguration({ extensionId: '${new URL(page.url()).host}', pinnedToToolbar: ${String(!isPinned)} })`);

    await expect.poll(() => page.title()).toBe(`pinned: ${String(isPinned)} ${String(!isPinned)}`);
});
