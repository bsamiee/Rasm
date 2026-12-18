import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = { tag: 'drawing-overlay', surface: 'div', mode: 'closed', css: '', zoom: 1.25 } as const;
const DARK = '@layer components { [popover] { color-scheme: dark; } }';
const LIGHT = '@layer components { [popover] { color-scheme: light; } }';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('localizes text, input hints, and nested templates in the language of the browser', async ({ page }) => {
    const localized = await page.evaluate(() => {
        const main = document.createElement('main');
        main.innerHTML = '<h1 data-message="title"></h1><input data-message="query" value="hatch"><template><button data-message="title"></button><template><span data-message="title"></span></template></template><span>Filename</span>';
        globalThis.window.modules.ContentUi.localize(main);
        return main.outerHTML;
    });

    expect(localized).toBe(
        '<main lang="en-US" dir="ltr"><h1 data-message="title">Choose a drawing</h1><input data-message="query" value="hatch" placeholder="Filter drawings"><template><button data-message="title">Choose a drawing</button><template><span data-message="title">Choose a drawing</span></template></template><span>Filename</span></main>',
    );
});

it('opens a manual popover in a shadow root page scripts cannot read', async ({ page }) => {
    const opened = await page.evaluate((options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const { surface } = Option.getOrThrow(ContentUi.open(options));
        return { shadowRoot: document.querySelector(options.tag)?.shadowRoot, popover: surface.popover, open: surface.matches(':popover-open'), zoom: surface.style.getPropertyValue('--page-zoom') };
    }, OPTIONS);

    expect(opened).toStrictEqual({ shadowRoot: null, popover: 'manual', open: true, zoom: '1.25' });
});

it('updates the open surface when opened again', async ({ page }) => {
    const reopened = await page.evaluate(
        ({ options, dark, light }) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const first = Option.getOrThrow(ContentUi.open({ ...options, css: dark }));
            const second = Option.getOrThrow(ContentUi.open({ ...options, css: light, zoom: 2, deferred: true }));
            return {
                hosts: document.querySelectorAll(options.tag).length,
                sameSurface: second.surface === first.surface,
                sameSignal: second.signal === first.signal,
                zoom: second.surface.style.getPropertyValue('--page-zoom'),
                scheme: getComputedStyle(second.surface).colorScheme,
                inert: second.surface.inert,
                open: second.surface.matches(':popover-open'),
            };
        },
        { options: OPTIONS, dark: DARK, light: LIGHT },
    );

    expect(reopened).toStrictEqual({ hosts: 1, sameSurface: true, sameSignal: true, zoom: '2', scheme: 'light', inert: false, open: true });
});

it('returns focus into the closed shadow root that held it', async ({ page }) => {
    const focused = await page.evaluate((options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const field = document.createElement('input');
        const section = document.createElement('section');
        const root = section.attachShadow({ mode: 'closed' });
        root.append(field);
        document.body.append(section);
        field.focus();
        const { surface } = Option.getOrThrow(ContentUi.open(options));
        const button = document.createElement('button');
        surface.append(button);
        button.focus();
        const taken = root.activeElement === null;
        ContentUi.close(surface);
        return { taken, returned: root.activeElement === field };
    }, OPTIONS);

    expect(focused).toStrictEqual({ taken: true, returned: true });
});

it('keeps a deferred surface hidden and inert until revealed', async ({ page }) => {
    const states = await page.evaluate((options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const { surface, reveal } = Option.getOrThrow(ContentUi.open({ ...options, deferred: true }));
        const read = () => ({ inert: surface.inert, open: surface.matches(':popover-open') });
        const deferred = read();
        reveal();
        return { deferred, revealed: read() };
    }, OPTIONS);

    expect(states).toStrictEqual({ deferred: { inert: true, open: false }, revealed: { inert: false, open: true } });
});

it('refuses to reveal a surface removed from its page', async ({ page }) => {
    const revealed = await page.evaluate((options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const { surface, reveal } = Option.getOrThrow(ContentUi.open({ ...options, deferred: true }));
        ContentUi.close(surface);
        return reveal();
    }, OPTIONS);

    expect(revealed).toBe(false);
});

it('lets styles of its caller win over its reset, and replaces them', async ({ page }) => {
    const schemes = await page.evaluate(
        ({ options, dark, light }) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const { surface, setCss } = Option.getOrThrow(ContentUi.open({ ...options, css: [dark] }));
            const opened = getComputedStyle(surface).colorScheme;
            setCss(light);
            return { opened, replaced: getComputedStyle(surface).colorScheme };
        },
        { options: OPTIONS, dark: DARK, light: LIGHT },
    );

    expect(schemes).toStrictEqual({ opened: 'dark', replaced: 'light' });
});

it('opens nothing in an SVG document', async ({ page, website }) => {
    await website.goto('/drawing.svg');
    await page.evaluate(async (url) => {
        const { Effect, Scripting, findTab, overlay } = globalThis.window.modules;
        await Effect.runPromise(Scripting.inject({ tabId: await findTab(url) }, { kind: 'script', file: overlay }));
    }, website.url());

    await expect(website.evaluate(() => document.documentElement.dataset['overlay'])).resolves.toBe('none');
});

it('aborts its signal when its host leaves the page, and opens with a live one afterwards', async ({ page }) => {
    const aborted = await page.evaluate(async (options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const first = Option.getOrThrow(ContentUi.open(options));
        const { promise, resolve } = Promise.withResolvers<unknown>();
        first.signal.addEventListener('abort', resolve, { once: true });
        document.querySelector(options.tag)?.remove();
        await promise;
        return { first: first.signal.aborted, second: Option.getOrThrow(ContentUi.open(options)).signal.aborted };
    }, OPTIONS);

    expect(aborted).toStrictEqual({ first: true, second: false });
});

it('closes a mounted surface with its scope', async ({ page }) => {
    const hosts = await page.evaluate(async (options) => {
        const { ContentUi, Effect, Option } = globalThis.window.modules;
        const count = () => document.querySelectorAll(options.tag).length;
        const { promise, resolve } = Promise.withResolvers<unknown>();
        const mounted = await ContentUi.mount(options).pipe(
            Effect.map((found) => {
                Option.getOrThrow(found).signal.addEventListener('abort', resolve, { once: true });
                return count();
            }),
            Effect.scoped,
            Effect.runPromise,
        );
        await promise;
        return { mounted, released: count() };
    }, OPTIONS);

    expect(hosts).toStrictEqual({ mounted: 1, released: 0 });
});

it.for([
    { motion: 'transition', css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { opacity: 1; }' },
    { motion: 'keyframe animation', css: '@keyframes exit { to { opacity: 0; } } [popover] { animation: exit 60s linear; transition: display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { animation: none; }' },
])('stays in the page until its closing $motion ends', async ({ css }, { page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const { surface, signal } = Option.getOrThrow(ContentUi.open(options));
            const toggled = () => {
                const { promise, resolve } = Promise.withResolvers<unknown>();
                surface.addEventListener('toggle', resolve, { once: true });
                return promise;
            };
            await toggled();
            const visible = surface.checkVisibility({ opacityProperty: true });
            const closed = toggled();
            ContentUi.close(surface);
            await closed;
            const closing = surface.isConnected;
            const { promise, resolve } = Promise.withResolvers<unknown>();
            signal.addEventListener('abort', resolve, { once: true });
            surface.getAnimations().forEach((animation) => animation.finish());
            await promise;
            return { visible, closing, ended: surface.isConnected };
        },
        { ...OPTIONS, css },
    );

    expect(states).toStrictEqual({ visible: true, closing: true, ended: false });
});

it('follows the zoom of its tab until it closes', async ({ page, website }) => {
    const setZoom = (zoom: number) =>
        page.evaluate(
            async ({ url, factor }) => {
                await browser.tabs.setZoom(await globalThis.window.modules.findTab(url), factor);
            },
            { url: website.url(), factor: zoom },
        );
    await page.evaluate(async (url) => {
        const { Effect, Scripting, findTab, overlay } = globalThis.window.modules;
        await Effect.runPromise(Scripting.inject({ tabId: await findTab(url) }, { kind: 'script', file: overlay }));
    }, website.url());
    await setZoom(1.5);
    await website.locator('html[data-tab-zoom="1.5"][data-surface-zoom="1.5"]').waitFor({ state: 'attached' });
    await website.getByRole('status').click();
    await website.locator(OPTIONS.tag).waitFor({ state: 'detached' });
    await setZoom(1.25);
    await website.locator('html[data-tab-zoom="1.25"]').waitFor({ state: 'attached' });

    await expect(website.evaluate(() => document.documentElement.dataset['surfaceZoom'])).resolves.toBe('1.5');
});
