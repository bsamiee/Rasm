import { cp, mkdtempDisposable } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { chromium, type Page } from '@playwright/test';
import { Array, Effect, Option } from 'effect';
import { inject, test } from 'vitest';
import manifest from '#/drawing-tools/manifest.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const launchChrome = Effect.gen(function* () {
    const { path } = yield* Effect.acquireDisposable(Effect.promise(() => mkdtempDisposable(join(tmpdir(), 'extension-'))));
    yield* Effect.promise(() => cp(inject('unpackedExtension'), path, { recursive: true }));
    const { origin } = new URL(yield* Effect.fromOption(Array.head(manifest.host_permissions)));
    const context = yield* Effect.acquireDisposable(Effect.promise(() => chromium.launchPersistentContext('', { channel: 'chromium', headless: true, locale: 'en-US', baseURL: origin, args: ['--enable-unsafe-extension-debugging'], ignoreDefaultArgs: ['--disable-extensions'] })));
    yield* Effect.promise(() => context.route(`${origin}/**`, (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Drawings</title>' })));
    yield* Effect.promise(() => context.route('**/*.svg', (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg"/>' })));
    const browser = yield* Effect.fromNullishOr(context.browser());
    const session = yield* Effect.acquireRelease(
        Effect.promise(() => browser.newBrowserCDPSession()),
        (held) => Effect.promise(() => held.detach()),
    );
    const { id } = yield* Effect.promise(() => session.send('Extensions.loadUnpacked', { path }));
    const pressToolbar = async (page: Page) => {
        await page.bringToFront();
        const { targetInfos } = await session.send('Target.getTargets', { filter: [{ type: 'tab' }] });
        const { targetId } = Option.getOrThrow(Array.findFirst(targetInfos, ({ url }) => url === page.url()));
        await session.send('Extensions.triggerAction', { id, targetId });
    };
    return { context, pressToolbar, url: new URL(manifest.options_page, `chrome-extension://${id}/`).href };
});

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend<{ $file: { readonly chrome: Effect.Success<typeof launchChrome> }; $test: { readonly page: Page; readonly website: Page } }>({
    chrome: [
        ({}, use) =>
            launchChrome.pipe(
                Effect.flatMap((chrome) => Effect.promise(() => use(chrome))),
                Effect.scoped,
                Effect.runPromise,
            ),
        { scope: 'file' },
    ],
    page: async ({ chrome: { context, url } }, use) => {
        await using page = await context.newPage();
        await page.goto(url);
        await page.evaluate(async () => {
            await navigator.serviceWorker.ready;
            await Promise.all([browser.storage.local.clear(), browser.storage.session.clear(), browser.storage.sync.clear()]);
        });
        await use(page);
    },
    website: async ({ chrome: { context }, page, task }, use) => {
        await using website = await context.newPage();
        await website.goto(`/${task.id}`);
        await page.evaluate(async (url) => browser.tabs.setZoomSettings(await globalThis.window.modules.findTab(url), { scope: 'per-tab' }), website.url());
        await use(website);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
