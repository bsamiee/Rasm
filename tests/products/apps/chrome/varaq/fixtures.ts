import { expect, type Frame, type Page } from '@playwright/test';
import { FixtureServer } from '@rasm/testing/playwright/fixture-server';
import { Cause, Effect, Option, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const decodeTabInfo = Schema.decodeUnknownSync(
    Schema.Struct({
        id: Schema.Int,
        windowId: Schema.Int,
        url: Schema.String,
        title: Schema.String,
        pinned: Schema.Boolean,
        muted: Schema.Boolean,
        discarded: Schema.Boolean,
        groupId: Schema.Int,
        splitViewId: Schema.Int,
    }),
);

const decodeMonolith = Schema.decodeUnknownSync(
    Schema.Struct({
        backdropFilter: Schema.String,
        borderStyle: Schema.String,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const findSwitcher = (page: Page, extensionId: string): Option.Option<Frame> => Option.fromUndefinedOr(page.frames().find((frame) => frame.url().startsWith(`chrome-extension://${extensionId}/switcher/page.html`)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = FixtureServer.test.extend<{
    readonly openSite: (url: string, title: string, body?: string) => Promise<Page>;
    readonly waitOverlay: (page: Page) => Promise<Frame>;
    readonly openOverlay: (page: Page, trigger?: 'command' | 'action') => Promise<Frame>;
    readonly waitClosed: (page: Page) => Promise<void>;
    readonly dismissOverlay: (page: Page) => Promise<void>;
    readonly activeTab: () => Promise<ReturnType<typeof decodeTabInfo>>;
    readonly activeTabUrl: () => Promise<string>;
    readonly monolith: (page: Page) => Promise<ReturnType<typeof decodeMonolith>>;
}>({
    openSite: ({ context }, use) =>
        use((url, title, body = '<p>Content</p>') =>
            Effect.gen(function* () {
                yield* Effect.promise(() =>
                    context.route(url, (route) =>
                        route.fulfill({
                            contentType: 'text/html; charset=utf-8',
                            body: `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><body><main><h1>${title}</h1>${body}</main></body></html>`,
                        }),
                    ),
                );
                const tab = yield* Effect.promise(() => context.newPage());
                yield* Effect.promise(() => tab.goto(url));
                yield* Effect.promise(() => tab.bringToFront());
                return tab;
            }).pipe(Effect.runPromise),
        ),
    waitOverlay: ({ extension }, use) =>
        use((page) =>
            Effect.gen(function* () {
                yield* Effect.promise(() => expect.poll(() => Option.isSome(findSwitcher(page, extension.id))).toBe(true));
                const frame = yield* findSwitcher(page, extension.id).pipe(Effect.fromOption(() => new Cause.UnknownError(extension.id, 'Switcher frame did not attach')));
                yield* Effect.promise(() => expect(frame.locator('.monolith')).toHaveAttribute('data-ready', 'true'));
                yield* Effect.promise(() => expect.poll(() => frame.evaluate(() => document.hasFocus()).catch(() => false)).toBe(true));
                return frame;
            }).pipe(Effect.runPromise),
        ),
    openOverlay: ({ extension, waitOverlay }, use) => use((page, trigger = 'command') => Effect.promise(() => (trigger === 'action' ? extension.act(page) : extension.command('cycle-forward', page))).pipe(Effect.andThen(Effect.promise(() => waitOverlay(page))), Effect.runPromise)),
    waitClosed: ({}, use) => use((page) => expect(page.locator('varaq-switcher')).toHaveCount(0)),
    dismissOverlay: ({ waitClosed }, use) =>
        use(async (page) => {
            await expect(page.locator('varaq-switcher')).toBeAttached();
            const closed = waitClosed(page);
            await Promise.race([closed, page.keyboard.down('Escape').then(() => closed)]).finally(() => page.keyboard.up('Escape'));
        }),
    activeTab: ({ extension }, use) =>
        use(() =>
            Effect.promise(() => extension.liveWorker()).pipe(
                Effect.flatMap((worker) =>
                    Effect.promise(() =>
                        worker.evaluate(() =>
                            browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => ({
                                id: tab?.id ?? browser.tabs.TAB_ID_NONE,
                                windowId: tab?.windowId ?? browser.windows.WINDOW_ID_NONE,
                                url: tab?.url ?? '',
                                title: tab?.title ?? '',
                                pinned: tab?.pinned ?? false,
                                muted: tab?.mutedInfo?.muted === true,
                                discarded: tab?.discarded ?? false,
                                groupId: tab?.groupId ?? -1,
                                splitViewId: tab?.splitViewId ?? browser.tabs.SPLIT_VIEW_ID_NONE,
                            })),
                        ),
                    ),
                ),
                Effect.map(decodeTabInfo),
                Effect.runPromise,
            ),
        ),
    activeTabUrl: ({ activeTab }, use) => use(() => activeTab().then(Struct.get('url'))),
    monolith: ({ extension }, use) =>
        use((page) =>
            extension
                .evaluate(
                    page,
                    "(() => { const host = document.querySelector('varaq-switcher'); const popover = (host && browser.dom.openOrClosedShadowRoot(host))?.querySelector(':popover-open'); const style = popover && getComputedStyle(popover, '::before'); return style && { backdropFilter: style.backdropFilter, borderStyle: style.borderTopStyle }; })()",
                )
                .then(decodeMonolith),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
