import { cp, mkdtempDisposable } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { chromium, type Page } from '@playwright/test';
import { UnpackedExtension } from '@rasm/web-extension/unpacked.node';
import { Array, Effect } from 'effect';
import { inject, test } from 'vitest';
import manifest from '#/sample-extension/manifest.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const launchChrome = Effect.gen(function* () {
    const { origin } = new URL(yield* Effect.fromOption(Array.head(manifest.host_permissions)));
    const context = yield* Effect.acquireDisposable(Effect.promise(() => chromium.launchPersistentContext('', { ...UnpackedExtension.launch, headless: true, locale: 'en-US', baseURL: origin })));
    yield* Effect.promise(() => context.route(`${origin}/**`, (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Drawings</title>' })));
    yield* Effect.promise(() => context.route('**/*.svg', (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg"/>' })));
    const load = Effect.acquireDisposable(Effect.promise(() => mkdtempDisposable(join(tmpdir(), 'extension-')))).pipe(
        Effect.tap(({ path }) => Effect.promise(() => cp(inject('unpackedExtension'), path, { recursive: true }))),
        Effect.flatMap(({ path }) => UnpackedExtension.load(context, path)),
        Effect.map((extension) => ({ extension, url: new URL(manifest.options_page, extension.origin).href })),
    );
    return { context, load, ...(yield* load) };
});

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test.extend<{ $file: { readonly chrome: Effect.Success<typeof launchChrome> }; $test: { readonly page: Page; readonly pressToolbar: (page: Page) => Promise<void>; readonly website: Page } }>({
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
    pressToolbar: ({ chrome: { extension } }, use) => use((page) => Effect.runPromise(extension.triggerAction(page))),
    website: async ({ chrome: { context }, page, task }, use) => {
        await using website = await context.newPage();
        await website.goto(`/${task.id}`);
        await page.evaluate(async (url) => browser.tabs.setZoomSettings(await globalThis.window.modules.findTab(url), { scope: 'per-tab' }), website.url());
        await use(website);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
