import type { Page } from '@playwright/test';
import { Function, Record } from 'effect';
import { expect } from 'vitest';
import { it } from '#/unpacked-extension';

// --- [FIXTURES] ------------------------------------------------------------------------

const CSS = Record.map({ initial: 'dark', replacement: 'light' }, (scheme) => `@layer reset, tokens, base, vendor, components, motion, app; @layer components { [popover] { color-scheme: ${scheme}; } } @layer vendor { [popover] { color-scheme: normal; } }`);
const OPTIONS = { tag: 'drawing-overlay', popover: 'div', mode: 'closed', css: '', zoom: 1.25 } as const;
const SHARE = { ...OPTIONS, mode: 'open' } as const;

const pressCenter = async (page: Page) => {
    const [x, y] = await page.evaluate(() => [innerWidth / 2, innerHeight / 2] as const);
    await page.mouse.click(x, y);
};

const screenChange = (page: Page) =>
    page.evaluate(() => {
        const { promise, resolve } = Promise.withResolvers<null>();
        document.addEventListener('fullscreenchange', () => resolve(null), { once: true });
        return promise;
    });

const setZoom = (page: Page, website: Page, zoom: number) =>
    page.evaluate(
        async ({ url, factor }) => {
            await browser.tabs.setZoom(await globalThis.window.modules.findTab(url), factor);
        },
        { url: website.url(), factor: zoom },
    );

const showScreen = async (page: Page, html: string, prepare: () => unknown = Function.constVoid) => {
    await page.evaluate((text) => {
        const { Array, Option, showDialogs } = globalThis.window.modules;
        showDialogs(text, ['top']);
        const { firstElementChild } = document.body;
        const roots = [document, firstElementChild instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(firstElementChild) : null];
        const screen = Option.getOrThrow(Array.findFirst(roots, (root) => Option.fromNullishOr(root?.querySelector('.screen'))));
        document.addEventListener(
            'click',
            () => {
                screen.requestFullscreen().catch(reportError);
            },
            { capture: true, once: true },
        );
    }, html);
    await prepare();
    await Promise.all([screenChange(page), page.mouse.click(1, 1)]);
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [LIFECYCLE]

it('opens a manual popover in a shadow root page scripts cannot read', async ({ page }) => {
    const opened = await page.evaluate((options) => {
        const { ExtensionOverlay, Option } = globalThis.window.modules;
        const { popover } = Option.getOrThrow(ExtensionOverlay.open(options));
        return { shadowRoot: document.querySelector(options.tag)?.shadowRoot, manual: popover.popover, open: popover.matches(':popover-open'), zoom: popover.style.getPropertyValue('--page-zoom') };
    }, OPTIONS);

    expect(opened).toStrictEqual({ shadowRoot: null, manual: 'manual', open: true, zoom: '1.25' });
});

it('updates the open overlay when opened again', async ({ page }) => {
    const reopened = await page.evaluate(
        ({ options, initial, replacement }) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const first = Option.getOrThrow(ExtensionOverlay.open({ ...options, css: initial }));
            const second = Option.getOrThrow(ExtensionOverlay.open({ ...options, css: replacement, zoom: 2, deferred: true }));
            return { hosts: document.querySelectorAll(options.tag).length, samePopover: second.popover === first.popover, zoom: second.popover.style.getPropertyValue('--page-zoom'), scheme: getComputedStyle(second.popover).colorScheme, inert: second.popover.inert, open: second.popover.matches(':popover-open') };
        },
        { options: OPTIONS, ...CSS },
    );

    expect(reopened).toStrictEqual({ hosts: 1, samePopover: true, zoom: '2', scheme: 'light', inert: false, open: true });
});

it('lets styles of its caller win over its reset in the order the caller gives their layers, and replaces them', async ({ page }) => {
    const schemes = await page.evaluate(
        ({ options, initial, replacement }) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const overlay = Option.getOrThrow(ExtensionOverlay.open({ ...options, css: initial }));
            const opened = getComputedStyle(overlay.popover).colorScheme;
            overlay.style(replacement);
            return { opened, replaced: getComputedStyle(overlay.popover).colorScheme };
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

it('lays a deferred overlay out unseen and inert until revealed', async ({ page }) => {
    const states = await page.evaluate((options) => {
        const { ExtensionOverlay, Option } = globalThis.window.modules;
        const overlay = Option.getOrThrow(ExtensionOverlay.open({ ...options, deferred: true }));
        const read = () => ({ isInert: overlay.popover.inert, isLaidOut: overlay.popover.checkVisibility(), isVisible: overlay.popover.checkVisibility({ opacityProperty: true }) });
        const deferred = read();
        overlay.reveal();
        return { deferred, revealed: read() };
    }, OPTIONS);

    expect(states).toStrictEqual({ deferred: { isInert: true, isLaidOut: true, isVisible: false }, revealed: { isInert: false, isLaidOut: true, isVisible: true } });
});

it.for(['removed by its page', 'closed before it was shown'] as const)('keeps an overlay unseen when its caller reveals it once it was %s', async (ended, { page }) => {
    const states = await page.evaluate(
        ({ options, act }) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const overlay = Option.getOrThrow(ExtensionOverlay.open({ ...options, deferred: true }));
            ({ 'removed by its page': () => document.querySelector(options.tag)?.remove(), 'closed before it was shown': () => overlay.close() })[act]();
            const revealed = overlay.reveal();
            const isVisible = overlay.popover.checkVisibility({ opacityProperty: true });
            overlay.popover.getAnimations().forEach((animation) => animation.finish());
            return { revealed, isVisible };
        },
        { options: { ...OPTIONS, css: '[popover] { transition: display 60s allow-discrete, overlay 60s allow-discrete; }' }, act: ended },
    );

    expect(states).toStrictEqual({ revealed: false, isVisible: false });

    await page.locator(OPTIONS.tag).waitFor({ state: 'detached' });
});

it('ends the signal of each caller that opened it, and stays away from a page that took it out', async ({ page }) => {
    const left = await page.evaluate(async (options) => {
        const { ExtensionOverlay, Option } = globalThis.window.modules;
        const field = document.createElement('input');
        document.body.append(field);
        const signals = ['first', 'second'].map(() => Option.getOrThrow(ExtensionOverlay.open(options)).signal);
        const { promise, resolve } = Promise.withResolvers<unknown>();
        document.querySelector(options.tag)?.remove();
        requestAnimationFrame(resolve);
        await promise;
        field.focus();
        return { ended: signals.map(({ aborted }) => aborted), hosts: document.querySelectorAll(options.tag).length };
    }, OPTIONS);

    expect(left).toStrictEqual({ ended: [true, true], hosts: 0 });
});

it('aborts its signal when its host leaves the page, and opens with a live one afterwards', async ({ page }) => {
    const aborted = await page.evaluate(async (options) => {
        const { ExtensionOverlay, Option } = globalThis.window.modules;
        const first = Option.getOrThrow(ExtensionOverlay.open(options));
        const { promise, resolve } = Promise.withResolvers<unknown>();
        first.signal.addEventListener('abort', resolve, { once: true });
        document.querySelector(options.tag)?.remove();
        await promise;
        return { first: first.signal.aborted, second: Option.getOrThrow(ExtensionOverlay.open(options)).signal.aborted };
    }, OPTIONS);

    expect(aborted).toStrictEqual({ first: true, second: false });
});

it('closes when disposed', async ({ page }) => {
    const hosts = await page.evaluate(async (options) => {
        const { ExtensionOverlay, Option } = globalThis.window.modules;
        const { promise, resolve } = Promise.withResolvers<unknown>();
        const count = () => document.querySelectorAll(options.tag).length;
        const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
        overlay.signal.addEventListener('abort', resolve, { once: true });
        const opened = count();
        overlay[Symbol.dispose]();
        await promise;
        return { opened, ended: count() };
    }, OPTIONS);

    expect(hosts).toStrictEqual({ opened: 1, ended: 0 });
});

// --- [FOCUS]

it.for(['input', 'iframe'] as const)('returns focus to the %s that held it in a closed shadow root', async (name, { page }) => {
    const focused = await page.evaluate(
        ({ options, name: tag }) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const field = document.createElement(tag);
            const section = document.createElement('section');
            const root = section.attachShadow({ mode: 'closed' });
            root.append(field);
            document.body.append(section);
            field.focus();
            const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
            const button = document.createElement('button');
            overlay.popover.append(button);
            button.focus();
            const isBlurred = root.activeElement === null;
            overlay.close();
            return { isBlurred, isRefocused: root.activeElement === field };
        },
        { options: OPTIONS, name },
    );

    expect(focused).toStrictEqual({ isBlurred: true, isRefocused: true });
});

it.for([
    { focused: 'a field', field: true, expected: 'ink' },
    { focused: 'nothing', field: false, expected: '' },
])('gives the keyboard back to the page once a frame inside it held it, with $focused focused before', async ({ field, expected }, { page }) => {
    const [frame] = await Promise.all([
        page.waitForEvent('frameattached'),
        page.evaluate(
            ({ options, prior }) => {
                const { ExtensionOverlay, Option } = globalThis.window.modules;
                const input = document.createElement('input');
                document.body.replaceChildren(input);
                document.body.addEventListener('keydown', ({ key }) => {
                    Object.assign(document.body.dataset, { keys: `${document.body.dataset['keys'] ?? ''}${key}` });
                });
                (prior ? input : undefined)?.focus();
                const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
                overlay.popover.append(Object.assign(document.createElement('iframe'), { srcdoc: '<input autofocus>' }));
                document.addEventListener('close-overlay', () => overlay.close(), { once: true });
            },
            { options: OPTIONS, prior: field },
        ),
    ]);
    await frame.locator('input').focus();
    await page.evaluate(() => document.dispatchEvent(new Event('close-overlay')));

    await page.keyboard.type('ink');

    await expect(page.evaluate(() => ({ keys: document.body.dataset['keys'], typed: document.querySelector('input')?.value }))).resolves.toStrictEqual({ keys: 'ink', typed: expected });
});

// --- [MOTION]

it.for([
    { motion: 'transition', css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { opacity: 1; }' },
    { motion: 'keyframe animation', css: '@keyframes exit { to { opacity: 0; } } [popover] { animation: exit 60s linear; transition: display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { animation: none; }' },
])('stays in the page until its closing $motion ends', async ({ css }, { page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
            const { popover, signal } = overlay;
            const toggled = () => {
                const { promise, resolve } = Promise.withResolvers<unknown>();
                popover.addEventListener('toggle', resolve, { once: true });
                return promise;
            };
            await toggled();
            const visible = popover.checkVisibility({ opacityProperty: true });
            const closed = toggled();
            overlay.close();
            await closed;
            const closing = popover.isConnected;
            const { promise, resolve } = Promise.withResolvers<unknown>();
            signal.addEventListener('abort', resolve, { once: true });
            popover.getAnimations().forEach((animation) => animation.finish());
            await promise;
            return { visible, closing, ended: popover.isConnected };
        },
        { ...OPTIONS, css },
    );

    expect(states).toStrictEqual({ visible: true, closing: true, ended: false });
});

it('runs its closing motion in full when told to close twice', async ({ page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
            overlay.close();
            overlay.close();
            const closing = overlay.popover.isConnected;
            const { promise, resolve } = Promise.withResolvers<unknown>();
            overlay.signal.addEventListener('abort', resolve, { once: true });
            overlay.popover.getAnimations().forEach((animation) => animation.finish());
            await promise;
            overlay.close();
            return { closing, ended: overlay.popover.isConnected };
        },
        { ...OPTIONS, css: '[popover] { transition: display 60s allow-discrete, overlay 60s allow-discrete; }' },
    );

    expect(states).toStrictEqual({ closing: true, ended: false });
});

it('stays when opened again during its closing motion', async ({ page }) => {
    const state = await page.evaluate(
        async (options) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const first = Option.getOrThrow(ExtensionOverlay.open(options));
            const motions = () => first.popover.getAnimations();
            first.close();
            const closing = motions();
            const second = Option.getOrThrow(ExtensionOverlay.open(options));
            closing.forEach((animation) => animation.finish());
            await Promise.allSettled([...closing, ...motions()].map(({ finished }) => finished));
            const { promise, resolve } = Promise.withResolvers<unknown>();
            requestAnimationFrame(resolve);
            await promise;
            return { moved: closing.length > 0, open: second.popover.matches(':popover-open'), aborted: second.signal.aborted };
        },
        { ...OPTIONS, css: '[popover] { transition: display 60s allow-discrete, overlay 60s allow-discrete; }' },
    );

    expect(state).toStrictEqual({ moved: true, open: true, aborted: false });
});

it('runs its closing motion in full when closed before its opening motion ends', async ({ page }) => {
    const states = await page.evaluate(
        async (options) => {
            const { ExtensionOverlay, Option } = globalThis.window.modules;
            const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
            const toggled = () => {
                const { promise, resolve } = Promise.withResolvers<unknown>();
                overlay.popover.addEventListener('toggle', resolve, { once: true });
                return promise;
            };
            await toggled();
            const opening = overlay.popover.getAnimations().length > 0;
            const closed = toggled();
            overlay.close();
            await closed;
            const painted = Promise.withResolvers<unknown>();
            requestAnimationFrame(painted.resolve);
            await painted.promise;
            const closing = overlay.popover.isConnected;
            const { promise, resolve } = Promise.withResolvers<unknown>();
            overlay.signal.addEventListener('abort', resolve, { once: true });
            overlay.popover.getAnimations().forEach((animation) => animation.finish());
            await promise;
            return { opening, closing, ended: overlay.popover.isConnected };
        },
        { ...OPTIONS, css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; &:popover-open { opacity: 1; @starting-style { opacity: 0; } } }' },
    );

    expect(states).toStrictEqual({ opening: true, closing: true, ended: false });
});

// --- [ZOOM]

it('follows the zoom of its tab until it closes', async ({ page, website }) => {
    await page.evaluate((url) => globalThis.window.modules.injectOverlay(url), website.url());
    await setZoom(page, website, 1.5);
    await website.locator('html[data-tab-zoom="1.5"][data-popover-zoom="1.5"]').waitFor({ state: 'attached' });
    await website.getByRole('status').click();
    await website.locator(OPTIONS.tag).waitFor({ state: 'detached' });
    await setZoom(page, website, 1.25);
    await website.locator('html[data-tab-zoom="1.25"]').waitFor({ state: 'attached' });

    await expect(website.evaluate(() => document.documentElement.dataset['popoverZoom'])).resolves.toBe('1.5');
});

it.for([1, 1.5])('finds the zoom of its page when its caller states none, %d as it opens, and follows it', async (opened, { page, website }) => {
    const note = website.getByText('Note');
    const sizeAt = (zoom: number) => note.evaluate((popover: HTMLElement, factor) => ({ inert: popover.inert, width: Math.round(popover.getBoundingClientRect().width * factor) }), zoom);
    await setZoom(page, website, opened);
    await website.locator('html[data-extension]').waitFor({ state: 'attached' });
    await website.evaluate(() => document.dispatchEvent(new Event('annotate')));

    await expect.poll(() => sizeAt(opened)).toStrictEqual({ inert: false, width: 300 });

    await setZoom(page, website, 2);

    await expect.poll(() => sizeAt(2)).toStrictEqual({ inert: false, width: 300 });
});

// --- [TOP_LAYER]

it.for([
    { page: 'has a dialog open', html: '<dialog id="top">Terms</dialog>', order: ['top'] },
    { page: 'has two dialogs open, the later one first in the document', html: '<dialog id="top">Terms</dialog><dialog id="first">Settings</dialog>', order: ['first', 'top'] },
    { page: 'has a dialog open inside a shadow root', html: '<div><template shadowrootmode="closed"><dialog id="top">Terms</dialog></template></div>', order: ['top'] },
    { page: 'draws a component with a shadow root in its corner', html: '<div style="position: fixed; inset: 0"><template shadowrootmode="closed"><p>Slide</p></template></div>', order: [] },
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

it.for([
    { screen: 'an element', html: '<main class="screen">Slide</main>', opened: 'before', ended: 'exitFullscreen' },
    { screen: 'an element', html: '<main class="screen">Slide</main>', opened: 'after', ended: 'remove' },
    { screen: 'an element whose shadow root draws none of its children', html: '<main class="screen"><template shadowrootmode="closed"><p>Slide</p></template></main>', opened: 'after', ended: 'exitFullscreen' },
    { screen: 'an element inside a shadow root', html: '<main><template shadowrootmode="closed"><section class="screen">Slide</section></template></main>', opened: 'before', ended: 'remove' },
    { screen: 'an element inside a modal dialog', html: '<dialog id="top"><section class="screen">Slide</section></dialog>', opened: 'before', ended: 'exitFullscreen' },
] as const)('takes a press over $screen in full screen, opened $opened it, and again once it ends by $ended', async ({ html, opened, ended }, { page }) => {
    const draw = () =>
        page.evaluate((options) => {
            globalThis.window.modules.drawShare(options);
        }, SHARE);
    const [before, after] = opened === 'before' ? [draw, Function.constVoid] : [Function.constVoid, draw];
    await showScreen(page, html, before);
    await after();

    await pressCenter(page);

    await expect(page.title()).resolves.toBe('pressed');

    await Promise.all([
        screenChange(page),
        page.evaluate(async (end) => {
            document.title = '';
            const screen = document.querySelector('main, dialog');
            await { exitFullscreen: () => document.exitFullscreen(), remove: () => screen?.remove() }[end]();
        }, ended),
    ]);
    await pressCenter(page);

    await expect(page.title()).resolves.toBe('pressed');
});

it.for(['video', 'iframe'])('opens nothing over a full-screen %s, which draws no other element', async (name, { page }) => {
    await showScreen(page, `<${name} class="screen"></${name}>`);

    const opened = await page.evaluate((options) => {
        const { ExtensionOverlay, Option } = globalThis.window.modules;
        return { isDrawn: Option.isSome(ExtensionOverlay.open(options)), hosts: document.querySelectorAll(options.tag).length };
    }, OPTIONS);

    expect(opened).toStrictEqual({ isDrawn: false, hosts: 0 });
});

it('keeps a frame it holds loaded while a dialog opens, closes and leaves the page under it', async ({ page }) => {
    await page.evaluate((options) => {
        const { popover } = globalThis.window.modules.drawShare(options);
        popover.append(Object.assign(document.createElement('iframe'), { srcdoc: '<title>Drawing</title><input>' }));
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
