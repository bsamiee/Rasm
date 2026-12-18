import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { chromium } from '@playwright/test';
import { chromeExtension } from '@rasm/web-extension/vite.node';
import { Effect, Exit, FileSystem, Schema, Scope } from 'effect';
import { build, mergeConfig } from 'vite';
import { test } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEBSITE = 'https://drawings.test';
const MANIFEST = { manifest_version: 3, name: 'Drawing tools', version: '1.0.0', default_locale: 'en', message_serialization: 'structured_clone', background: { service_worker: 'worker.js', type: 'module' }, options_page: 'page.html', permissions: ['scripting', 'storage', 'tabs'], host_permissions: [`${WEBSITE}/*`] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildExtension = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const copy = yield* fs.makeTempDirectoryScoped({ directory: join(import.meta.dirname, 'node_modules'), prefix: '.drawing-tools-' });
    const root = join(copy, 'drawing-tools');
    yield* Effect.forEach(['package.json', 'drawing-tools'], (path) => fs.copy(join(import.meta.dirname, path), join(copy, path)), { discard: true });
    yield* fs.writeFileString(join(root, 'manifest.json'), yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))(MANIFEST));
    const outDir = join(root, 'unpacked');
    yield* Effect.promise(() => build(mergeConfig(chromeExtension(), { configFile: false, root, logLevel: 'silent', build: { outDir } })));
    return outDir;
});
const launchChrome = Effect.gen(function* () {
    const path = yield* buildExtension;
    const context = yield* Effect.acquireDisposable(Effect.promise(() => chromium.launchPersistentContext('', { channel: 'chromium', headless: true, locale: 'en-US', baseURL: WEBSITE, args: ['--enable-unsafe-extension-debugging'], ignoreDefaultArgs: ['--disable-extensions'] })));
    yield* Effect.promise(() => context.route(`${WEBSITE}/**`, (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Drawings</title>' })));
    yield* Effect.promise(() => context.route('**/*.svg', (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg"/>' })));
    const browser = yield* Effect.fromNullishOr(context.browser());
    const session = yield* Effect.promise(() => browser.newBrowserCDPSession());
    const { id } = yield* Effect.promise(() => session.send('Extensions.loadUnpacked', { path }));
    return { context, url: `chrome-extension://${id}/${MANIFEST.options_page}` };
}).pipe(Effect.provide(layer));

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    .extend('website', async ({ chrome: { context } }, { onCleanup }) => {
        const website = await context.newPage();
        onCleanup(() => website.close());
        await website.goto('/');
        return website;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
