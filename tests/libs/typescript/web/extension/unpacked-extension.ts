import { basename, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { chromium } from '@playwright/test';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Array, Effect, Exit, FileSystem, Scope } from 'effect';
import { build, mergeConfig } from 'vite';
import { test } from 'vitest';
import manifest from '#/drawing-tools/manifest.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const SOURCE = fileURLToPath(new URL('./drawing-tools/', import.meta.url));

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildExtension = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const copy = yield* fs.makeTempDirectoryScoped({ directory: join(import.meta.dirname, 'node_modules'), prefix: '.drawing-tools-' });
    const root = join(copy, basename(SOURCE));
    yield* Effect.all([fs.copy(join(dirname(SOURCE), 'package.json'), join(copy, 'package.json')), fs.copy(SOURCE, root)], { concurrency: 'unbounded', discard: true });
    const outDir = join(root, 'unpacked');
    yield* Effect.promise(() => build(mergeConfig(chromeExtension(), { configFile: false, root, logLevel: 'silent', build: { outDir } })));
    return outDir;
});
const launchChrome = Effect.gen(function* () {
    const path = yield* buildExtension;
    const { origin } = new URL(yield* Effect.fromOption(Array.head(manifest.host_permissions)));
    const context = yield* Effect.acquireDisposable(Effect.promise(() => chromium.launchPersistentContext('', { channel: 'chromium', headless: true, locale: 'en-US', baseURL: origin, args: ['--enable-unsafe-extension-debugging'], ignoreDefaultArgs: ['--disable-extensions'] })));
    yield* Effect.promise(() => context.route(`${origin}/**`, (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Drawings</title>' })));
    yield* Effect.promise(() => context.route('**/*.svg', (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg"/>' })));
    const browser = yield* Effect.fromNullishOr(context.browser());
    const { id } = yield* Effect.acquireRelease(
        Effect.promise(() => browser.newBrowserCDPSession()),
        (session) => Effect.promise(() => session.detach()),
    ).pipe(
        Effect.flatMap((session) => Effect.promise(() => session.send('Extensions.loadUnpacked', { path }))),
        Effect.scoped,
    );
    return { context, url: new URL(manifest.options_page, `chrome-extension://${id}/`).href };
}).pipe(Effect.provide(layer));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = test
    .extend('chrome', { scope: 'file' }, ({}, { onCleanup }) => {
        const scope = Scope.makeUnsafe();
        onCleanup(() => Effect.runPromise(Scope.close(scope, Exit.void)));
        return launchChrome.pipe(Effect.provideService(Scope.Scope, scope), Effect.runPromise);
    })
    .extend('page', async ({ chrome: { context, url } }, { onCleanup }) => {
        const page = await context.newPage();
        onCleanup(() => page.close());
        await page.goto(url);
        await page.evaluate(async () => {
            await navigator.serviceWorker.ready;
            await Promise.all([browser.storage.local.clear(), browser.storage.session.clear(), browser.storage.sync.clear()]);
        });
        return page;
    })
    .extend('website', async ({ chrome: { context }, page }, { onCleanup }) => {
        const website = await context.newPage();
        onCleanup(() => website.close());
        await website.goto('/');
        await page.evaluate(async (url) => browser.tabs.setZoomSettings(await globalThis.window.modules.findTab(url), { scope: 'per-tab' }), website.url());
        return website;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
