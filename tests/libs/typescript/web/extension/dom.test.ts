import { dirname, join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { chromium } from '@playwright/test';
import type { ContentUi } from '@rasm/web-extension/content-ui';
import type { localize } from '@rasm/web-extension/localize';
import { Effect, Exit, FileSystem, type Option, Record, Schema, Scope } from 'effect';
import { build } from 'vite';
import { expect, it as base, onTestFinished } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Window {
        readonly fixture: {
            readonly ContentUi: typeof ContentUi;
            readonly localize: typeof localize;
            readonly Effect: typeof Effect;
            readonly Option: typeof Option;
            readonly setZoom: (url: string, zoom: number) => Promise<void>;
            readonly whenAborted: (signal: AbortSignal) => Promise<void>;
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
    permissions: ['tabs'],
    content_scripts: [{ matches: [`${HOST}*`], js: ['content.js'] }],
};
const MESSAGES = { title: { message: 'Choose a drawing' }, query: { message: 'Filter drawings' } };
const SOURCES = {
    'fixture.ts': `import { ContentUi } from '@rasm/web-extension/content-ui';
import { localize } from '@rasm/web-extension/localize';
import { Effect, Option } from 'effect';
async function setZoom(url, zoom) {
    const [tab] = await browser.tabs.query({url});
    return browser.tabs.setZoom(tab.id, zoom);
}
function whenAborted(signal) {
    return signal.aborted
        ? Promise.resolve()
        : new Promise((resolve, reject) => {
              const deadline = AbortSignal.timeout(4000);
              signal.addEventListener('abort', resolve, { once: true, signal: deadline });
              deadline.addEventListener('abort', () => reject(new Error('Host did not abort in time')), { once: true, signal });
          });
}
Object.assign(globalThis, { fixture: { ContentUi, localize, Effect, Option, setZoom, whenAborted } });`,
    'worker.ts': `import { Zoom } from '@rasm/web-extension/zoom';
browser.tabs.onZoomChange.addListener(Zoom.forward);`,
    'content.ts': `import { Zoom } from '@rasm/web-extension/zoom';
const surface = document.createElement('output');
const controller = new AbortController();
Object.assign(surface, { textContent: 'Detach zoom listener' });
document.body.append(surface);
Zoom.follow(surface, 1, controller.signal);
surface.addEventListener('click', () => controller.abort());
browser.runtime.onMessage.addListener(({ pageZoom }) => { surface.dataset.delivered = String(pageZoom); });`,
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
    yield* Effect.forEach(
        Record.toEntries(files),
        ([file, text]) => {
            const target = join(folder, file);
            return fs.makeDirectory(dirname(target), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(target, text)));
        },
        { discard: true },
    );
    yield* Effect.forEach(
        ['fixture', 'worker', 'content'] as const,
        (entry) =>
            Effect.promise(() =>
                build({
                    configFile: false,
                    root: folder,
                    logLevel: 'silent',
                    build: { outDir: out, emptyOutDir: false, lib: { entry: join(folder, `${entry}.ts`), formats: [entry === 'content' ? 'iife' : 'es'], name: 'fixture', fileName: () => `${entry}.js` } },
                }),
            ),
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
    return { context, url: `chrome-extension://${id}/fixture.html` };
}).pipe(Effect.provide(layer));

const it = base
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

it('localizes accessible text and input hints, including inert template content, from the loaded locale', async ({ page }) => {
    await page.evaluate(() => {
        const { Option: options, localize } = globalThis.window.fixture;
        document.body.innerHTML = '<main><h1 data-message="title"></h1><input aria-label="Drawing filter" data-message="query" value="existing"><template><button data-message="title"></button></template><span>Filename</span></main>';
        const root = options.fromNullishOr(document.querySelector('main')).pipe(options.getOrThrowWith(() => new Error('Fixture markup missing')));
        const template = options.fromNullishOr(root.querySelector('template')).pipe(options.getOrThrowWith(() => new Error('Fixture markup missing')));
        localize(root);
        root.append(template.content.cloneNode(true));
    });
    const root = page.getByRole('main');
    const field = root.getByRole('textbox', { name: 'Drawing filter' });
    const actual = await Promise.all([root.getByRole('heading', { name: 'Choose a drawing' }).count(), root.getByRole('button', { name: 'Choose a drawing' }).count(), field.getAttribute('placeholder'), field.inputValue(), root.getAttribute('lang'), root.getAttribute('dir'), root.getByText('Filename').count()]);

    expect(actual).toStrictEqual([1, 1, 'Filter drawings', 'existing', 'en-US', 'ltr', 1]);
});

it('localizes controls in templates nested inside another inert template', async ({ page }) => {
    const text = await page.evaluate(() => {
        const { Option: options, localize } = globalThis.window.fixture;
        document.body.innerHTML = '<main><template><section><template><button data-message="title"></button></template></section></template></main>';
        const root = options.fromNullishOr(document.querySelector('main')).pipe(options.getOrThrowWith(() => new Error('Fixture markup missing')));
        const inner = options.fromNullishOr(root.querySelector('template')).pipe(
            options.flatMap((outer) => options.fromNullishOr(outer.content.querySelector('template'))),
            options.getOrThrowWith(() => new Error('Fixture markup missing')),
        );
        localize(root);
        return inner.content.querySelector('button')?.textContent;
    });

    expect(text).toBe('Choose a drawing');
});

it('opens a single manual popover in a closed shadow root, keeps its signal on repeat open and restores focus into a previously closed shadow', async ({ page }) => {
    const result = await page.evaluate((options) => {
        const owner = document.createElement('section');
        const prior = owner.attachShadow({ mode: 'closed' });
        const input = document.createElement('input');
        prior.append(input);
        document.body.append(owner);
        input.focus();
        const first = globalThis.window.fixture.ContentUi.open(options);
        const root = globalThis.window.fixture.Option.liftPredicate(first.surface.getRootNode(), (node): node is ShadowRoot => node instanceof ShadowRoot).pipe(globalThis.window.fixture.Option.getOrThrowWith(() => new TypeError('Content UI is not shadow mounted')));
        const control = document.createElement('button');
        control.textContent = 'Select drawing';
        first.surface.append(control);
        control.focus();
        const second = globalThis.window.fixture.ContentUi.open(options);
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
        globalThis.window.fixture.ContentUi.close(first.surface);
        return { ...state, restored: prior.activeElement === input };
    }, OPTIONS);

    expect(result).toStrictEqual({ count: 1, closed: true, popover: 'manual', opened: true, focused: true, sameSurface: true, sameSignal: true, zoom: '1.25', restored: true });

    await page.locator(OPTIONS.tag).waitFor({ state: 'detached' });
});

it('aborts detached hosts and scoped mounts, then allocates a new live signal when reopened', async ({ page }) => {
    const state = await page.evaluate(async (optionsArg) => {
        const { ContentUi, Effect: effects, Option: options, whenAborted } = globalThis.window.fixture;
        const first = ContentUi.open(optionsArg);
        const host = options.fromNullishOr(document.querySelector(optionsArg.tag)).pipe(options.getOrThrowWith(() => new Error('Content UI host missing')));
        host.remove();
        await whenAborted(first.signal);
        const { mounted, active } = await effects.runPromise(effects.scoped(effects.map(ContentUi.mount(optionsArg), (current) => ({ mounted: current, active: current.surface.matches(':popover-open') && !current.signal.aborted }))));
        await whenAborted(mounted.signal);
        return { detached: first.signal.aborted, distinct: first.signal !== mounted.signal, active, released: mounted.signal.aborted, hostCount: document.querySelectorAll(optionsArg.tag).length };
    }, OPTIONS);

    expect(state).toStrictEqual({ detached: true, distinct: true, active: true, released: true, hostCount: 0 });
});

it('retains the host during an animated close and disconnects after the transition completes', async ({ page }) => {
    const result = await page.evaluate(async (options) => {
        const { ContentUi, Effect: effects, whenAborted } = globalThis.window.fixture;
        const { surface, signal } = ContentUi.open({ ...options, css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { opacity: 1; }' });
        await effects.runPromise(
            effects.callback<void>((resume) => {
                const frame = requestAnimationFrame(() => resume(effects.void));
                return effects.sync(() => cancelAnimationFrame(frame));
            }),
        );
        const opacityBefore = getComputedStyle(surface).opacity;
        const toggled = effects.runPromise(
            effects.callback<void>((resume) => {
                const onToggle = (event: Event) => (event instanceof ToggleEvent && event.newState === 'closed' ? resume(effects.void) : undefined);
                surface.addEventListener('toggle', onToggle);
                return effects.sync(() => surface.removeEventListener('toggle', onToggle));
            }),
        );
        ContentUi.close(surface);
        await toggled;
        const retained = surface.isConnected && !signal.aborted;
        const animations = surface.getAnimations();
        animations.forEach((animation) => animation.finish());
        await whenAborted(signal);
        return { opacityBefore, retained, animated: animations.length > 0, disconnected: !surface.isConnected, aborted: signal.aborted };
    }, OPTIONS);

    expect(result).toStrictEqual({ opacityBefore: '1', retained: true, animated: true, disconnected: true, aborted: true });
});

it('forwards native tab zoom changes to its content surface until abort removes the listener', async ({ extension: { context }, page }) => {
    const host = await context.newPage();
    onTestFinished(() => host.close());
    await host.goto(HOST);
    const surface = host.getByRole('status');
    await surface.waitFor();

    await expect(surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).resolves.toBe('1');

    await page.evaluate(({ url, zoom }) => globalThis.window.fixture.setZoom(url, zoom), { url: HOST, zoom: 1.5 });

    await expect.poll(() => surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).toBe('1.5');

    await surface.click();

    await page.evaluate(({ url, zoom }) => globalThis.window.fixture.setZoom(url, zoom), { url: HOST, zoom: 2 });

    await expect.poll(() => surface.evaluate((item) => item.dataset['delivered'])).toBe('2');
    await expect(surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).resolves.toBe('1.5');
});
