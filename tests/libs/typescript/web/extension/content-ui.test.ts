import type { Page } from '@playwright/test';
import { Record } from 'effect';
import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [FIXTURES] ------------------------------------------------------------------------

const OPTIONS = { tag: 'drawing-overlay', surface: 'div', mode: 'closed', css: '', zoom: 1.25 } as const;
const SHARE = { ...OPTIONS, mode: 'open' } as const;
const CSS = Record.map({ initial: 'dark', replacement: 'light' }, (scheme) => `@layer components { [popover] { color-scheme: ${scheme}; } }`);

const pressCenter = async (page: Page) => {
    const [x, y] = await page.evaluate(() => [innerWidth / 2, innerHeight / 2] as const);
    await page.mouse.click(x, y);
};

// --- [TESTS] ---------------------------------------------------------------------------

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
        ({ options, initial, replacement }) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const first = Option.getOrThrow(ContentUi.open({ ...options, css: initial }));
            const second = Option.getOrThrow(ContentUi.open({ ...options, css: replacement, zoom: 2, deferred: true }));
            return { hosts: document.querySelectorAll(options.tag).length, sameSurface: second.surface === first.surface, zoom: second.surface.style.getPropertyValue('--page-zoom'), scheme: getComputedStyle(second.surface).colorScheme, inert: second.surface.inert, open: second.surface.matches(':popover-open') };
        },
        { options: OPTIONS, ...CSS },
    );

    expect(reopened).toStrictEqual({ hosts: 1, sameSurface: true, zoom: '2', scheme: 'light', inert: false, open: true });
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
        const ui = Option.getOrThrow(ContentUi.open(options));
        const button = document.createElement('button');
        ui.surface.append(button);
        button.focus();
        const taken = root.activeElement === null;
        ui.close();
        return { taken, returned: root.activeElement === field };
    }, OPTIONS);

    expect(focused).toStrictEqual({ taken: true, returned: true });
});

it.for([
    { focused: 'a field', field: true, expected: 'ink' },
    { focused: 'nothing', field: false, expected: '' },
])('gives the keyboard back to the page once a frame of its surface held it, with $focused focused before', async ({ field, expected }, { page }) => {
    const [frame] = await Promise.all([
        page.waitForEvent('frameattached'),
        page.evaluate(
            ({ options, prior }) => {
                const { ContentUi, Option } = globalThis.window.modules;
                const input = document.createElement('input');
                document.body.replaceChildren(input);
                document.body.addEventListener('keydown', ({ key }) => {
                    Object.assign(document.body.dataset, { keys: `${document.body.dataset['keys'] ?? ''}${key}` });
                });
                (prior ? input : undefined)?.focus();
                const ui = Option.getOrThrow(ContentUi.open(options));
                ui.surface.append(Object.assign(document.createElement('iframe'), { srcdoc: '<input autofocus>' }));
                document.addEventListener('close-surface', () => ui.close(), { once: true });
            },
            { options: OPTIONS, prior: field },
        ),
    ]);
    await frame.locator('input').focus();
    await page.evaluate(() => document.dispatchEvent(new Event('close-surface')));

    await page.keyboard.type('ink');

    await expect(page.evaluate(() => ({ keys: document.body.dataset['keys'], typed: document.querySelector('input')?.value }))).resolves.toStrictEqual({ keys: 'ink', typed: expected });
});

it('lays a deferred surface out unseen and inert until revealed', async ({ page }) => {
    const states = await page.evaluate((options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const ui = Option.getOrThrow(ContentUi.open({ ...options, deferred: true }));
        const read = () => ({ inert: ui.surface.inert, laidOut: ui.surface.checkVisibility(), seen: ui.surface.checkVisibility({ opacityProperty: true }) });
        const deferred = read();
        ui.reveal();
        return { deferred, revealed: read() };
    }, OPTIONS);

    expect(states).toStrictEqual({ deferred: { inert: true, laidOut: true, seen: false }, revealed: { inert: false, laidOut: true, seen: true } });
});

it('refuses to reveal a surface removed from its page', async ({ page }) => {
    const revealed = await page.evaluate((options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const ui = Option.getOrThrow(ContentUi.open(options));
        document.querySelector(options.tag)?.remove();
        return ui.reveal();
    }, OPTIONS);

    expect(revealed).toBe(false);
});

it('lets styles of its caller win over its reset, and replaces them', async ({ page }) => {
    const schemes = await page.evaluate(
        ({ options, initial, replacement }) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const ui = Option.getOrThrow(ContentUi.open({ ...options, css: initial }));
            const opened = getComputedStyle(ui.surface).colorScheme;
            ui.style(replacement);
            return { opened, replaced: getComputedStyle(ui.surface).colorScheme };
        },
        { options: OPTIONS, ...CSS },
    );

    expect(schemes).toStrictEqual({ opened: 'dark', replaced: 'light' });
});

it('opens nothing in an SVG document', async ({ page, website }) => {
    await website.goto('/drawing.svg');
    await page.evaluate((url) => globalThis.window.modules.injectOverlay(url), website.url());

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

it('closes when disposed', async ({ page }) => {
    const hosts = await page.evaluate(async (options) => {
        const { ContentUi, Option } = globalThis.window.modules;
        const { promise, resolve } = Promise.withResolvers<unknown>();
        const count = () => document.querySelectorAll(options.tag).length;
        const ui = Option.getOrThrow(ContentUi.open(options));
        ui.signal.addEventListener('abort', resolve, { once: true });
        const opened = count();
        ui[Symbol.dispose]();
        await promise;
        return { opened, ended: count() };
    }, OPTIONS);

    expect(hosts).toStrictEqual({ opened: 1, ended: 0 });
});

it.for([
    { motion: 'transition', css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { opacity: 1; }' },
    { motion: 'keyframe animation', css: '@keyframes exit { to { opacity: 0; } } [popover] { animation: exit 60s linear; transition: display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { animation: none; }' },
])('stays in the page until its closing $motion ends', async ({ css }, { page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const ui = Option.getOrThrow(ContentUi.open(options));
            const { surface, signal } = ui;
            const toggled = () => {
                const { promise, resolve } = Promise.withResolvers<unknown>();
                surface.addEventListener('toggle', resolve, { once: true });
                return promise;
            };
            await toggled();
            const visible = surface.checkVisibility({ opacityProperty: true });
            const closed = toggled();
            ui.close();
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

it('runs its closing motion in full when told to close twice', async ({ page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const ui = Option.getOrThrow(ContentUi.open(options));
            ui.close();
            ui.close();
            const closing = ui.surface.isConnected;
            const { promise, resolve } = Promise.withResolvers<unknown>();
            ui.signal.addEventListener('abort', resolve, { once: true });
            ui.surface.getAnimations().forEach((animation) => animation.finish());
            await promise;
            ui.close();
            return { closing, ended: ui.surface.isConnected };
        },
        { ...OPTIONS, css: '[popover] { transition: display 60s allow-discrete, overlay 60s allow-discrete; }' },
    );

    expect(states).toStrictEqual({ closing: true, ended: false });
});

it('runs its closing motion in full when closed before its opening motion ends', async ({ page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ContentUi, Option } = globalThis.window.modules;
            const ui = Option.getOrThrow(ContentUi.open(options));
            const toggled = () => {
                const { promise, resolve } = Promise.withResolvers<unknown>();
                ui.surface.addEventListener('toggle', resolve, { once: true });
                return promise;
            };
            await toggled();
            const opening = ui.surface.getAnimations().length > 0;
            const closed = toggled();
            ui.close();
            await closed;
            const painted = Promise.withResolvers<unknown>();
            requestAnimationFrame(painted.resolve);
            await painted.promise;
            const closing = ui.surface.isConnected;
            const { promise, resolve } = Promise.withResolvers<unknown>();
            ui.signal.addEventListener('abort', resolve, { once: true });
            ui.surface.getAnimations().forEach((animation) => animation.finish());
            await promise;
            return { opening, closing, ended: ui.surface.isConnected };
        },
        { ...OPTIONS, css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; &:popover-open { opacity: 1; @starting-style { opacity: 0; } } }' },
    );

    expect(states).toStrictEqual({ opening: true, closing: true, ended: false });
});

it('follows the zoom of its tab until it closes', async ({ page, website }) => {
    const setZoom = (zoom: number) =>
        page.evaluate(
            async ({ url, factor }) => {
                await browser.tabs.setZoom(await globalThis.window.modules.findTab(url), factor);
            },
            { url: website.url(), factor: zoom },
        );
    await page.evaluate((url) => globalThis.window.modules.injectOverlay(url), website.url());
    await setZoom(1.5);
    await website.locator('html[data-tab-zoom="1.5"][data-surface-zoom="1.5"]').waitFor({ state: 'attached' });
    await website.getByRole('status').click();
    await website.locator(OPTIONS.tag).waitFor({ state: 'detached' });
    await setZoom(1.25);
    await website.locator('html[data-tab-zoom="1.25"]').waitFor({ state: 'attached' });

    await expect(website.evaluate(() => document.documentElement.dataset['surfaceZoom'])).resolves.toBe('1.5');
});

it.for([
    { page: 'has a dialog open', html: '<dialog id="top">Terms</dialog>', order: ['top'] },
    { page: 'has two dialogs open, the later one first in the document', html: '<dialog id="top">Terms</dialog><dialog id="first">Settings</dialog>', order: ['first', 'top'] },
    { page: 'has a dialog open inside a shadow root', html: '<div><template shadowrootmode="closed"><dialog id="top">Terms</dialog></template></div>', order: ['top'] },
])('takes a press over a page that $page', async ({ html, order }, { page }) => {
    await page.evaluate(
        ({ options, html: text, order: ids }) => {
            const { drawShare, showDialogs } = globalThis.window.modules;
            showDialogs(text, ids);
            drawShare(options);
        },
        { options: SHARE, html, order },
    );

    await pressCenter(page);

    await expect(page.title()).resolves.toBe('pressed');
});

it.for([
    { change: 'opens', html: '<dialog id="top">Terms</dialog>', order: ['top'], steps: [] },
    { change: 'opens inside a shadow root', html: '<div><template shadowrootmode="closed"><dialog id="top">Terms</dialog></template></div>', order: ['top'], steps: [] },
    { change: 'opens and closes', html: '<dialog id="top">Terms</dialog>', order: ['top'], steps: ['close'] },
    { change: 'opens and closes over another dialog', html: '<dialog id="top">Terms</dialog><dialog id="first">Settings</dialog>', order: ['first', 'top'], steps: ['close'] },
    { change: 'opens and leaves the page', html: '<dialog id="top">Terms</dialog>', order: ['top'], steps: ['remove'] },
] as const)('takes a press after a dialog $change under it', async ({ html, order, steps }, { page }) => {
    await page.evaluate(
        ({ options, html: text, order: ids }) => {
            const { drawShare, showDialogs } = globalThis.window.modules;
            drawShare(options);
            showDialogs(text, ids);
        },
        { options: SHARE, html, order },
    );
    await page.evaluate((acts) => acts.forEach((act) => document.querySelector<HTMLDialogElement>('#top')?.[act]()), steps);

    await pressCenter(page);

    await expect(page.title()).resolves.toBe('pressed');
});

it('keeps a frame it holds loaded while a dialog opens, closes and leaves the page under it', async ({ page }) => {
    await page.evaluate((options) => {
        const { surface } = globalThis.window.modules.drawShare(options);
        surface.append(Object.assign(document.createElement('iframe'), { srcdoc: '<title>Drawing</title><input>' }));
    }, SHARE);
    const field = page.frameLocator('iframe').getByRole('textbox');
    await field.fill('kept');

    await page.evaluate(() => globalThis.window.modules.showDialogs('<dialog id="top">Terms</dialog>', ['top']));

    await expect(field.inputValue()).resolves.toBe('kept');

    await page.evaluate(() => {
        const dialog = document.querySelector('dialog');
        dialog?.close();
        dialog?.remove();
    });

    await expect(field.inputValue()).resolves.toBe('kept');
    await expect(page.locator('iframe').isVisible()).resolves.toBe(true);
});

it('stays closed when the dialog it sits in leaves the page during its closing motion', async ({ page }) => {
    const left = await page.evaluate(
        async ({ options, css }) => {
            const { drawShare, showDialogs } = globalThis.window.modules;
            showDialogs('<dialog id="top">Terms</dialog>', ['top']);
            const overlay = drawShare({ ...options, css });
            const { promise, resolve } = Promise.withResolvers<void>();
            overlay.signal.addEventListener('abort', () => resolve(), { once: true });
            overlay.close();
            document.querySelector('dialog')?.remove();
            await promise;
            return document.querySelector(options.tag);
        },
        { options: SHARE, css: '@layer motion { [popover] { transition: opacity 10s, display 10s allow-discrete, overlay 10s allow-discrete; &:not(:popover-open) { opacity: 0; } } }' },
    );

    expect(left).toBeNull();
});
