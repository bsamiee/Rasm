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
import { expect, onTestFinished, test } from 'vitest';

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
const MANIFEST = {
    manifest_version: 3,
    name: 'Content UI fixture',
    version: '1.0.0',
    default_locale: 'en',
    background: { service_worker: 'worker.js', type: 'module' },
    permissions: ['scripting', 'storage', 'tabs'],
    host_permissions: [`${HOST}*`],
    content_scripts: [{ matches: [`${HOST}*`], js: ['content.js'] }],
};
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
const OPTIONS = { tag: 'drawing-overlay', surface: 'div', mode: 'closed', css: '[popover] { margin: 0; }', zoom: 1.25 } as const;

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

it('localizes accessible text and input hints, including nested inert templates, from the loaded locale', async ({ page }) => {
    const nested = await page.evaluate(() => {
        const { fixture } = globalThis.window;
        document.body.innerHTML = '<main><h1 data-message="title"></h1><input aria-label="Drawing filter" data-message="query" value="existing"><template><button data-message="title"></button><template><span data-message="title"></span></template></template><span>Filename</span></main>';
        const root = fixture.Option.fromNullishOr(document.querySelector('main')).pipe(fixture.Option.getOrThrowWith(() => new Error('Fixture markup missing')));
        const template = fixture.Option.fromNullishOr(root.querySelector('template')).pipe(fixture.Option.getOrThrowWith(() => new Error('Fixture markup missing')));
        fixture.ContentUi.localize(root);
        root.append(template.content.cloneNode(true));
        return template.content.querySelector('template')?.content.querySelector('span')?.textContent;
    });
    const root = page.getByRole('main');
    const field = root.getByRole('textbox', { name: 'Drawing filter' });
    const actual = await Promise.all([root.getByRole('heading', { name: 'Choose a drawing' }).count(), root.getByRole('button', { name: 'Choose a drawing' }).count(), field.getAttribute('placeholder'), field.inputValue(), root.getAttribute('lang'), root.getAttribute('dir'), root.getByText('Filename').count()]);

    expect([...actual, nested]).toStrictEqual([1, 1, 'Filter drawings', 'existing', 'en-US', 'ltr', 1, 'Choose a drawing']);
});

it('opens a single manual popover in a closed shadow root, keeps its signal on repeat open and restores focus into a previously closed shadow', async ({ page }) => {
    const result = await page.evaluate((options) => {
        const { fixture } = globalThis.window;
        const owner = document.createElement('section');
        const prior = owner.attachShadow({ mode: 'closed' });
        const input = document.createElement('input');
        prior.append(input);
        document.body.append(owner);
        input.focus();
        const first = fixture.openUi(options);
        const root = fixture.Option.liftPredicate(first.surface.getRootNode(), (node): node is ShadowRoot => node instanceof ShadowRoot).pipe(fixture.Option.getOrThrowWith(() => new TypeError('Content UI is not shadow mounted')));
        const control = document.createElement('button');
        control.textContent = 'Select drawing';
        first.surface.append(control);
        control.focus();
        const second = fixture.openUi(options);
        const state = {
            count: document.querySelectorAll(options.tag).length,
            closed: root.host.shadowRoot === null,
            popover: first.surface.popover,
            opened: first.surface.matches(':popover-open'),
            focused: root.activeElement === control,
            sameSurface: first.surface === second.surface,
            sameSignal: first.signal === second.signal,
            zoom: first.surface.style.getPropertyValue('--page-zoom'),
        };
        fixture.ContentUi.close(first.surface);
        return { ...state, restored: prior.activeElement === input };
    }, OPTIONS);

    expect(result).toStrictEqual({ count: 1, closed: true, popover: 'manual', opened: true, focused: true, sameSurface: true, sameSignal: true, zoom: '1.25', restored: true });

    await page.locator(OPTIONS.tag).waitFor({ state: 'detached' });
});

it('layers its base reset below consumer layers, defers reveal until ready, reuses base sheet on setCss, and guards detached reveal', async ({ page }) => {
    const result = await page.evaluate((options) => {
        const { fixture } = globalThis.window;
        const handle = fixture.openUi({ ...options, deferred: true, css: ['@layer components { :host > [popover] { color-scheme: dark; } }'] });
        const root = fixture.Option.liftPredicate(handle.surface.getRootNode(), (node): node is ShadowRoot => node instanceof ShadowRoot).pipe(fixture.Option.getOrThrowWith(() => new TypeError('Content UI is not shadow mounted')));
        const [baseSheet] = root.adoptedStyleSheets;
        const beforeReveal = { inert: handle.surface.inert, opened: handle.surface.matches(':popover-open') };
        handle.reveal();
        const afterReveal = { inert: handle.surface.inert, opened: handle.surface.matches(':popover-open'), scheme: getComputedStyle(handle.surface).colorScheme };
        handle.setCss('@layer components { :host > [popover] { color-scheme: light; } }');
        const reusedBase = root.adoptedStyleSheets[0] === baseSheet;
        const updatedScheme = getComputedStyle(handle.surface).colorScheme;
        fixture.ContentUi.close(handle.surface);
        root.host.remove();
        handle.reveal();
        return { beforeReveal, afterReveal, reusedBase, updatedScheme, detachedAfterReveal: !handle.surface.isConnected };
    }, OPTIONS);

    expect(result).toStrictEqual({ beforeReveal: { inert: true, opened: false }, afterReveal: { inert: false, opened: true, scheme: 'dark' }, reusedBase: true, updatedScheme: 'light', detachedAfterReveal: true });
});

it('updates zoom and stylesheets on repeat ContentUi.open without leaving an open popover inert', async ({ page }) => {
    const result = await page.evaluate((options) => {
        const { fixture } = globalThis.window;
        const first = fixture.openUi({ ...options, zoom: 1.25, css: '@layer components { :host > [popover] { color-scheme: dark; } }' });
        const root = fixture.Option.liftPredicate(first.surface.getRootNode(), (node): node is ShadowRoot => node instanceof ShadowRoot).pipe(fixture.Option.getOrThrowWith(() => new TypeError('Content UI is not shadow mounted')));
        const [baseSheet] = root.adoptedStyleSheets;
        const before = { zoom: first.surface.style.getPropertyValue('--page-zoom'), scheme: getComputedStyle(first.surface).colorScheme, inert: first.surface.inert, opened: first.surface.matches(':popover-open') };
        const second = fixture.openUi({ ...options, zoom: 2, css: '@layer components { :host > [popover] { color-scheme: light; } }', deferred: true });
        const after = {
            sameSurface: first.surface === second.surface,
            sameSignal: first.signal === second.signal,
            reusedBase: root.adoptedStyleSheets[0] === baseSheet,
            zoom: second.surface.style.getPropertyValue('--page-zoom'),
            scheme: getComputedStyle(second.surface).colorScheme,
            inert: second.surface.inert,
            opened: second.surface.matches(':popover-open'),
        };
        fixture.ContentUi.close(second.surface);
        return { before, after };
    }, OPTIONS);

    expect(result).toStrictEqual({
        before: { zoom: '1.25', scheme: 'dark', inert: false, opened: true },
        after: { sameSurface: true, sameSignal: true, reusedBase: true, zoom: '2', scheme: 'light', inert: false, opened: true },
    });
});

it('returns Option.none() without throwing on non-HTML image/svg+xml documents', async ({ extension: { context } }) => {
    const svgPage = await context.newPage();
    onTestFinished(() => svgPage.close());
    await svgPage.goto(`${HOST}graphic.svg`);

    await expect.poll(() => svgPage.evaluate(() => document.documentElement.dataset['contentUi'])).toBe('none');
});

it('aborts detached hosts and scoped mounts, then allocates a new live signal when reopened', async ({ page }) => {
    const state = await page.evaluate(async (options) => {
        const { fixture } = globalThis.window;
        const first = fixture.openUi(options);
        const host = fixture.Option.fromNullishOr(document.querySelector(options.tag)).pipe(fixture.Option.getOrThrowWith(() => new Error('Content UI host missing')));
        host.remove();
        await fixture.whenAborted(first.signal);
        const { mounted, active } = await fixture.Effect.runPromise(
            fixture.Effect.scoped(
                fixture.Effect.map(fixture.ContentUi.mount(options), (found) => {
                    const current = fixture.Option.getOrThrowWith(found, () => new Error('Content UI mount returned none'));
                    return { mounted: current, active: current.surface.matches(':popover-open') && !current.signal.aborted };
                }),
            ),
        );
        await fixture.whenAborted(mounted.signal);
        return { detached: first.signal.aborted, distinct: first.signal !== mounted.signal, active, released: mounted.signal.aborted, hostCount: document.querySelectorAll(options.tag).length };
    }, OPTIONS);

    expect(state).toStrictEqual({ detached: true, distinct: true, active: true, released: true, hostCount: 0 });
});

it('retains the host during animated transition and keyframe closes until animations complete', async ({ page }) => {
    const result = await page.evaluate(async (options) => {
        const { fixture } = globalThis.window;
        const transitionHandle = fixture.openUi({ ...options, css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { opacity: 1; }' });
        const transition = await fixture.closeAnimated(transitionHandle.surface, transitionHandle.signal);
        const keyframeHandle = fixture.openUi({ ...options, css: '@keyframes exit { 0% { opacity: 1; } 100% { opacity: 0; } } :host > [popover] { animation: exit 60s linear; transition: display 60s allow-discrete, overlay 60s allow-discrete; } :host > [popover]:popover-open { animation: none; }' });
        const keyframe = await fixture.closeAnimated(keyframeHandle.surface, keyframeHandle.signal);
        return { transition, keyframe };
    }, OPTIONS);

    expect(result).toStrictEqual({
        transition: { opacityBefore: '1', retained: true, animated: true, disconnected: true, aborted: true },
        keyframe: { opacityBefore: '1', retained: true, animated: true, disconnected: true, aborted: true },
    });
});

it('executes script files, 0-arg, static-arg, and zoom-callback injections via Scripting.inject', async ({ extension: { context }, page }) => {
    const host = await context.newPage();
    onTestFinished(() => host.close());
    await host.goto(HOST);

    const result = await page.evaluate(async (url) => {
        const { fixture } = globalThis.window;
        const tabId = await fixture.setZoom(url, 1.5);
        const injected = await fixture.Effect.runPromise(
            fixture.Effect.gen(function* () {
                const script = yield* fixture.Scripting.inject({ tabId }, { kind: 'script', file: 'injected.js' });
                const zeroArg = yield* fixture.Scripting.inject({ tabId }, { kind: 'injection', func: () => document.title });
                const staticArg = yield* fixture.Scripting.inject({ tabId }, { kind: 'injection', func: (tag: string, value: number) => `${tag}:${value}`, args: ['static', 7] });
                const zoomArg = yield* fixture.Scripting.inject({ tabId }, { kind: 'injection', func: (factor: number) => factor * 10, args: (zoom) => [zoom] });
                return { scriptZoom: script.zoom, title: zeroArg.results[0]?.result, labeled: staticArg.results[0]?.result, scaled: zoomArg.results[0]?.result, zoomMatch: zoomArg.zoom };
            }),
        );
        await fixture.setZoom(url, 1);
        return injected;
    }, HOST);

    expect(result).toStrictEqual({ scriptZoom: 1.5, title: 'Host page', labeled: 'static:7', scaled: 15, zoomMatch: 1.5 });
    await expect(host.evaluate(() => document.documentElement.dataset['scriptRuns'])).resolves.toBe('1');
});

it('forwards native tab zoom changes through Scripting.forwardZoom until close detaches the listener', async ({ extension: { context }, page }) => {
    const host = await context.newPage();
    onTestFinished(() => host.close());
    await host.goto(HOST);
    const surface = host.getByRole('status');
    await surface.waitFor();

    await expect(surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).resolves.toBe('1');

    await page.evaluate(({ url, zoom }) => globalThis.window.fixture.setZoom(url, zoom), { url: HOST, zoom: 1.5 });

    await expect.poll(() => surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).toBe('1.5');

    await surface.click();
    await host.locator('zoom-fixture').waitFor({ state: 'detached' });

    await page.evaluate(({ url, zoom }) => globalThis.window.fixture.setZoom(url, zoom), { url: HOST, zoom: 1.25 });

    await expect.poll(() => host.evaluate(() => document.documentElement.dataset['delivered'])).toBe('1.25');
    await expect(host.evaluate(() => document.documentElement.dataset['zoom'])).resolves.toBe('1.5');
});

it('persists strings and binaries through Storage.keyValueStore and isolates Storage.changes per area', async ({ page }) => {
    const result = await page.evaluate(() => {
        const { fixture } = globalThis.window;
        const Change = fixture.Schema.Struct({ alpha: fixture.Schema.optionalKey(fixture.Schema.Struct({ newValue: fixture.Schema.optionalKey(fixture.Schema.String) })) });
        return fixture.Effect.runPromise(
            fixture.Effect.scoped(
                fixture.Effect.gen(function* () {
                    const store = yield* fixture.KeyValueStore.KeyValueStore;
                    yield* store.clear;
                    const watched = yield* fixture.Stream.take(fixture.Storage.changes('local', Change), 1).pipe(fixture.Stream.runCollect, fixture.Effect.forkScoped);
                    yield* fixture.Effect.repeat(fixture.Effect.yieldNow, { until: fixture.hasLocalStorageListeners });
                    yield* fixture.Effect.promise(() => fixture.setSessionStorage({ alpha: 'session-only' }));
                    yield* store.set('alpha', 'one');
                    yield* store.set('beta', 'two');
                    yield* store.set('bin', new Uint8Array([4, 8, 15]));
                    yield* fixture.Effect.promise(() => fixture.setLocalStorage({ num: 42 }));
                    const { value, binary, nonString, keys, size } = yield* fixture.Effect.all({ value: store.get('alpha'), binary: store.getUint8Array('bin'), nonString: store.get('num'), keys: store.keys, size: store.size });
                    yield* store.remove('bin');
                    yield* store.clearPrefix('al');
                    const afterPrefix = yield* store.keys;
                    yield* store.clearPrefix('');
                    const afterClearAll = yield* store.keys;
                    const [change] = yield* fixture.Fiber.join(watched);
                    return { value, binary: binary === undefined ? undefined : [...binary], nonString, keys: keys.toSorted(), size, afterPrefix: afterPrefix.toSorted(), afterClearAll, change };
                }),
            ).pipe(fixture.Effect.provide(fixture.Storage.keyValueStore('local'))),
        );
    });

    expect(result).toStrictEqual({ value: 'one', binary: [4, 8, 15], nonString: undefined, keys: ['alpha', 'beta', 'bin', 'num'], size: 4, afterPrefix: ['beta', 'num'], afterClearAll: [], change: { alpha: { newValue: 'one' } } });
});

it('streams schema-decoded messages over Scripting.port, disconnects on scope close, and fails send after disconnect', async ({ page }) => {
    const result = await page.evaluate(async () => {
        const { fixture } = globalThis.window;
        const Request = fixture.Schema.Struct({ ping: fixture.Schema.String });
        const Reply = fixture.Schema.Struct({ echo: Request });
        const received = await fixture.Effect.runPromise(
            fixture.Effect.scoped(
                fixture.Effect.gen(function* () {
                    const channel = yield* fixture.Scripting.port(fixture.connect('echo'), Reply, { outgoing: Request });
                    yield* channel.send({ ping: 'ok' });
                    return yield* fixture.Stream.runCollect(channel.messages);
                }),
            ),
        );
        const closed = await fixture.Effect.runPromise(
            fixture.Effect.gen(function* () {
                const scope = yield* fixture.Scope.make();
                const channel = yield* fixture.Scripting.port(fixture.connect('stay'), Request).pipe(fixture.Effect.provideService(fixture.Scope.Scope, scope));
                yield* fixture.Scope.close(scope, fixture.Exit.void);
                const sendFailure = yield* fixture.Effect.flip(channel.send({ ping: 'after-close' }));
                return fixture.Schema.is(fixture.ExtensionError)(sendFailure) ? { isExtensionError: true, reason: sendFailure.reason._tag } : { isExtensionError: false, reason: undefined };
            }),
        );
        return { received, ...closed };
    });

    expect(result).toStrictEqual({ received: [{ echo: { ping: 'ok' } }], isExtensionError: true, reason: 'Unavailable' });
});
