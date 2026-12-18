import { dirname, join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { chromium } from '@playwright/test';
import type { ContentUi } from '@rasm/web-extension/content-ui';
import type { ExtensionError } from '@rasm/web-extension/errors';
import type { Scripting } from '@rasm/web-extension/scripting';
import type { Storage } from '@rasm/web-extension/storage';
import { Effect, Exit, type Fiber, FileSystem, type Option, Record, Schema, Scope, type Stream } from 'effect';
import type { KeyValueStore } from 'effect/persistence';
import { build } from 'vite';
import { test } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Window {
        readonly fixture: {
            readonly ContentUi: typeof ContentUi;
            readonly ExtensionError: typeof ExtensionError;
            readonly Scripting: typeof Scripting;
            readonly Storage: typeof Storage;
            readonly Effect: typeof Effect;
            readonly Exit: typeof Exit;
            readonly Fiber: typeof Fiber;
            readonly KeyValueStore: typeof KeyValueStore;
            readonly Option: typeof Option;
            readonly Schema: typeof Schema;
            readonly Scope: typeof Scope;
            readonly Stream: typeof Stream;
            readonly connect: (name: string) => Parameters<typeof Scripting.port>[0];
            readonly openUi: <K extends keyof HTMLElementTagNameMap>(options: Parameters<typeof ContentUi.open<K>>[0]) => Option.Option.Value<ReturnType<typeof ContentUi.open<K>>>;
            readonly hasLocalStorageListeners: () => boolean;
            readonly setSessionStorage: (items: Record.ReadonlyRecord<string, unknown>) => Promise<void>;
            readonly setLocalStorage: (items: Record.ReadonlyRecord<string, unknown>) => Promise<void>;
            readonly setZoom: (url: string, zoom: number) => Promise<number>;
            readonly whenAborted: (signal: AbortSignal) => Promise<void>;
            readonly closeAnimated: (surface: HTMLElement, signal: AbortSignal) => Promise<{ readonly opacityBefore: string; readonly retained: boolean; readonly animated: boolean; readonly disconnected: boolean; readonly aborted: boolean }>;
        };
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST = 'https://extension-fixture.test/';
const MANIFEST = { manifest_version: 3, name: 'Content UI fixture', version: '1.0.0', default_locale: 'en', background: { service_worker: 'worker.js', type: 'module' }, permissions: ['scripting', 'storage', 'tabs'], host_permissions: [`${HOST}*`], content_scripts: [{ matches: [`${HOST}*`], js: ['content.js'] }] };
const MESSAGES = { title: { message: 'Choose a drawing' }, query: { message: 'Filter drawings' } };
const SOURCES = {
    'fixture.ts': `import { ContentUi } from '@rasm/web-extension/content-ui';
import { ExtensionError } from '@rasm/web-extension/errors';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Effect, Exit, Fiber, Option, Schema, Scope, Stream } from 'effect';
import { KeyValueStore } from 'effect/persistence';
const openUi = (options) => Option.getOrThrowWith(ContentUi.open(options), () => new Error('Content UI did not open'));
const setZoom = async (url, zoom) => { const [tab] = await browser.tabs.query({ url }); await browser.tabs.setZoom(tab.id, zoom); return tab.id; };
const whenAborted = (signal) => signal.aborted ? Promise.resolve() : new Promise((resolve, reject) => { const deadline = AbortSignal.timeout(4000); signal.addEventListener('abort', resolve, { once: true, signal: deadline }); deadline.addEventListener('abort', () => reject(new Error('Host did not abort in time')), { once: true, signal }); });
const closeAnimated = async (surface, signal) => {
    await new Promise((resolve) => requestAnimationFrame(() => resolve()));
    const opacityBefore = getComputedStyle(surface).opacity;
    const toggled = new Promise((resolve) => { const onToggle = (event) => { if (event instanceof ToggleEvent && event.newState === 'closed') { surface.removeEventListener('toggle', onToggle); resolve(); } }; surface.addEventListener('toggle', onToggle); });
    ContentUi.close(surface);
    await toggled;
    const retained = surface.isConnected && !signal.aborted;
    const animations = surface.getAnimations();
    animations.forEach((animation) => animation.finish());
    await whenAborted(signal);
    return { opacityBefore, retained, animated: animations.length > 0, disconnected: !surface.isConnected, aborted: signal.aborted };
};
const connect = (name) => browser.runtime.connect({ name });
const hasLocalStorageListeners = () => browser.storage.local.onChanged.hasListeners();
const setSessionStorage = (items) => browser.storage.session.set(items);
const setLocalStorage = (items) => browser.storage.local.set(items);
Object.assign(globalThis, { fixture: { ContentUi, ExtensionError, Scripting, Storage, Effect, Exit, Fiber, KeyValueStore, Option, Schema, Scope, Stream, connect, openUi, hasLocalStorageListeners, setSessionStorage, setLocalStorage, setZoom, whenAborted, closeAnimated } });`,
    'worker.ts': `import { Scripting } from '@rasm/web-extension/scripting';
import { Effect } from 'effect';
Scripting.forwardZoom().pipe(Effect.andThen(Effect.never), Effect.scoped, Effect.runFork);
browser.runtime.onConnect.addListener((port) => { if (port.name === 'echo') { port.onMessage.addListener((message) => { port.postMessage({ echo: message }); port.disconnect(); }); } });`,
    'content.ts': `import { ContentUi } from '@rasm/web-extension/content-ui';
import { Option } from 'effect';
Option.match(ContentUi.open({ tag: 'zoom-fixture', surface: 'output', mode: 'open', css: '', zoom: 1 }), {
    onNone: () => document.documentElement.setAttribute('data-content-ui', 'none'),
    onSome: ({ surface }) => {
        Object.assign(surface, { textContent: 'Detach zoom listener' });
        surface.addEventListener('click', () => ContentUi.close(surface));
        browser.runtime.onMessage.addListener(({ pageZoom }) => { document.documentElement.dataset.delivered = String(pageZoom); document.documentElement.dataset.zoom = surface.style.getPropertyValue('--page-zoom'); });
    },
});`,
    'injected.ts': `document.documentElement.dataset.scriptRuns = String(Number(document.documentElement.dataset.scriptRuns ?? '0') + 1);`,
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const withExtension = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const folder = yield* fs.makeTempDirectoryScoped({ directory: import.meta.dirname, prefix: '.fixture-' });
    const out = join(folder, 'unpacked');
    const files = {
        ...SOURCES,
        'unpacked/manifest.json': yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))(MANIFEST),
        'unpacked/_locales/en/messages.json': yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))(MESSAGES),
        'unpacked/fixture.html': '<!doctype html><html><head><meta charset="utf-8"><title>Fixture</title><script type="module" src="fixture.js"></script></head><body></body></html>',
    };
    yield* Effect.forEach(Record.toEntries(files), ([file, text]) => fs.makeDirectory(dirname(join(folder, file)), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(join(folder, file), text))), { discard: true });
    yield* Effect.forEach(
        ['fixture', 'worker', 'content', 'injected'] as const,
        (entry) => Effect.promise(() => build({ configFile: false, root: folder, logLevel: 'silent', build: { outDir: out, emptyOutDir: false, lib: { entry: join(folder, `${entry}.ts`), formats: [entry === 'content' || entry === 'injected' ? 'iife' : 'es'], name: 'fixture', fileName: () => `${entry}.js` } } })),
        { discard: true },
    );
    const context = yield* Effect.acquireRelease(
        Effect.promise(() => chromium.launchPersistentContext('', { channel: 'chrome', headless: true, locale: 'en-US', args: ['--enable-unsafe-extension-debugging'], ignoreDefaultArgs: ['--disable-extensions'] })),
        (opened) => Effect.promise(() => opened.close()),
    );
    const browser = yield* Effect.fromNullishOr(context.browser());
    const session = yield* Effect.acquireRelease(
        Effect.promise(() => browser.newBrowserCDPSession()),
        (opened) => Effect.promise(() => opened.detach()),
    );
    const { id } = yield* Effect.promise(() => session.send('Extensions.loadUnpacked', { path: out }));
    yield* Effect.promise(() => context.route(HOST, (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Host page</title><main>Drawings</main>' })));
    yield* Effect.promise(() => context.route(`${HOST}graphic.svg`, (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10"/></svg>' })));
    return { context, url: `chrome-extension://${id}/fixture.html` };
}).pipe(Effect.provide(layer));

const it = test
    .extend('extension', { scope: 'file' }, ({}, { onCleanup }) => {
        const scope = Scope.makeUnsafe();
        onCleanup(() => Effect.runPromise(Scope.close(scope, Exit.void)));
        return withExtension.pipe(Effect.provideService(Scope.Scope, scope), Effect.runPromise);
    })
    .extend('page', async ({ extension: { context, url } }, { onCleanup }) => {
        const page = await context.newPage();
        onCleanup(() => page.close());
        await page.goto(url);
        await page.waitForFunction(() => Boolean(globalThis.window.fixture));
        return page;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const browserExtension = { host: HOST, it } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { browserExtension };
