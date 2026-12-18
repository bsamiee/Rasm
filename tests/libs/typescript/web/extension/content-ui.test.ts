import { expect, onTestFinished } from 'vitest';
import { browserExtension } from '#/browser-extension';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = { tag: 'drawing-overlay', surface: 'div', mode: 'closed', css: '[popover] { margin: 0; }', zoom: 1.25 } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

browserExtension.it('localizes accessible text and input hints, including nested inert templates, from the loaded locale', async ({ page }) => {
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

browserExtension.it('opens a single manual popover in a closed shadow root, keeps its signal on repeat open and restores focus into a previously closed shadow', async ({ page }) => {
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

browserExtension.it('layers its base reset below consumer layers, defers reveal until ready, reuses base sheet on setCss, and guards detached reveal', async ({ page }) => {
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

browserExtension.it('updates zoom and stylesheets on repeat ContentUi.open without leaving an open popover inert', async ({ page }) => {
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

    expect(result).toStrictEqual({ before: { zoom: '1.25', scheme: 'dark', inert: false, opened: true }, after: { sameSurface: true, sameSignal: true, reusedBase: true, zoom: '2', scheme: 'light', inert: false, opened: true } });
});

browserExtension.it('returns Option.none() without throwing on non-HTML image/svg+xml documents', async ({ extension: { context } }) => {
    const svgPage = await context.newPage();
    onTestFinished(() => svgPage.close());
    await svgPage.goto(`${browserExtension.host}graphic.svg`);

    await expect.poll(() => svgPage.evaluate(() => document.documentElement.dataset['contentUi'])).toBe('none');
});

browserExtension.it('aborts detached hosts and scoped mounts, then allocates a new live signal when reopened', async ({ page }) => {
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

browserExtension.it('retains the host during animated transition and keyframe closes until animations complete', async ({ page }) => {
    const result = await page.evaluate(async (options) => {
        const { fixture } = globalThis.window;
        const transitionHandle = fixture.openUi({ ...options, css: '[popover] { opacity: 0; transition: opacity 60s, display 60s allow-discrete, overlay 60s allow-discrete; } [popover]:popover-open { opacity: 1; }' });
        const transition = await fixture.closeAnimated(transitionHandle.surface, transitionHandle.signal);
        const keyframeHandle = fixture.openUi({ ...options, css: '@keyframes exit { 0% { opacity: 1; } 100% { opacity: 0; } } :host > [popover] { animation: exit 60s linear; transition: display 60s allow-discrete, overlay 60s allow-discrete; } :host > [popover]:popover-open { animation: none; }' });
        const keyframe = await fixture.closeAnimated(keyframeHandle.surface, keyframeHandle.signal);
        return { transition, keyframe };
    }, OPTIONS);

    expect(result).toStrictEqual({ transition: { opacityBefore: '1', retained: true, animated: true, disconnected: true, aborted: true }, keyframe: { opacityBefore: '1', retained: true, animated: true, disconnected: true, aborted: true } });
});

browserExtension.it('forwards native tab zoom changes through Scripting.forwardZoom until close detaches the listener', async ({ extension: { context }, page }) => {
    const host = await context.newPage();
    onTestFinished(() => host.close());
    await host.goto(browserExtension.host);
    const surface = host.getByRole('status');
    await surface.waitFor();

    await expect(surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).resolves.toBe('1');

    await page.evaluate(({ url, zoom }) => globalThis.window.fixture.setZoom(url, zoom), { url: browserExtension.host, zoom: 1.5 });

    await expect.poll(() => surface.evaluate((item) => item.style.getPropertyValue('--page-zoom'))).toBe('1.5');

    await surface.click();
    await host.locator('zoom-fixture').waitFor({ state: 'detached' });

    await page.evaluate(({ url, zoom }) => globalThis.window.fixture.setZoom(url, zoom), { url: browserExtension.host, zoom: 1.25 });

    await expect.poll(() => host.evaluate(() => document.documentElement.dataset['delivered'])).toBe('1.25');
    await expect(host.evaluate(() => document.documentElement.dataset['zoom'])).resolves.toBe('1.5');
});
