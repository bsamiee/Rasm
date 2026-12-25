import { type CDPSession, expect } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { measureLayoutShift } from '@rasm/testing/playwright/measure-layout-shift';
import { waitForPaint } from '@rasm/testing/playwright/wait-for-paint';
import { Array, Effect, Number, Result } from 'effect';
import { SwitcherPage } from '#/switcher-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const flatten = <N extends { readonly children?: readonly N[]; readonly shadowRoots?: readonly N[]; readonly pseudoElements?: readonly N[] }>(node: N): readonly N[] => [node, ...[node.children, node.shadowRoots, node.pseudoElements].flatMap((nested = []) => nested.flatMap(flatten))];

const piercedNodes = (session: CDPSession) => session.send('DOM.getDocument', { depth: -1, pierce: true }).then(({ root }) => flatten(root));

const isPopover = ({ attributes = [] }: { readonly attributes?: readonly string[] }) => attributes.some((name, index) => index % 2 === 0 && name === 'popover');

const readSize = (surface: Element) => {
    const { width, height } = surface.getBoundingClientRect();
    return { width, height };
};

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PAGE]

it('returns focus to the field focused before the panel when Escape closes it', async ({ page, switcher }) => {
    await switcher.openTab('https://alpha.test/', 'Alpha');
    await switcher.open();
    await page.getByRole('textbox', { name: 'Input' }).focus();
    await switcher.pressShortcut();

    await switcher.dismiss();

    await expect(page.getByRole('textbox', { name: 'Input' })).toBeFocused();
});

it('switches to a pressed tab over a page that has a modal dialog open', async ({ page, switcher }) => {
    await switcher.openTab('https://alpha.test/', 'Alpha');
    await switcher.openTab('https://beta.test/', 'Beta');
    await switcher.open({ body: '<dialog>Terms</dialog>' });
    await page.evaluate(() => document.querySelector('dialog')?.showModal());
    const panel = await switcher.pressShortcut();
    await switcher.waitForReveal();

    await panel.locator('.card', { hasText: 'Alpha' }).click();

    await expect.poll(() => switcher.activeUrl()).toBe('https://alpha.test/');
});

it('shifts no page content as the panel opens, steps, and closes', async ({ page, switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open();

    const shift = await measureLayoutShift(page, async () => {
        await switcher.pressShortcut();
        await page.keyboard.press('ArrowRight');
        await switcher.dismiss();
    });

    expect(shift).toBe(0);
});

it('opens its frame at the height of its panel, which then resizes it no more', async ({ page, extension, switcher }) => {
    await page.addInitScript(() => {
        globalThis.addEventListener(
            'resize',
            () => {
                document.documentElement.dataset['resizedTo'] = `${innerHeight}`;
            },
            { once: true },
        );
    });
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open();

    const panel = await switcher.triggerAction();

    const height = await panel
        .locator('.panel')
        .evaluate(readSize)
        .then((size) => size.height);
    await expect.poll(() => extension.evaluate(page, "browser.dom.openOrClosedShadowRoot(document.querySelector('varaq-switcher')).querySelector('[popover]').style.getPropertyValue('--panel-block-size')")).toBe(`${height}px`);
    await waitForPaint(page);
    await waitForPaint(panel);
    expect(await panel.locator('html').getAttribute('data-resized-to')).toBeNull();
    expect(await panel.evaluate(() => innerHeight)).toBe(height);
});

it('leaves no popover, frame, shadow host, or growth in nodes and listeners on the page after 10 open and close cycles', async ({ page, context, switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open();
    const session = await context.newCDPSession(page);
    await session.send('Performance.enable');
    await session.send('HeapProfiler.enable');
    const repeatCycle = (times: number) =>
        Effect.promise(async () => {
            await page.keyboard.down('Alt');
            const panel = await switcher.pressShortcut();
            await panel.locator('.query-input').press('ArrowRight');
            await switcher.dismiss();
            await page.keyboard.up('Alt');
        }).pipe(Effect.repeat({ times: times - 1 }), Effect.runPromise);
    const measure = async () => {
        await waitForPaint(page);
        await session.send('HeapProfiler.collectGarbage');
        await session.send('HeapProfiler.collectGarbage');
        const { metrics } = await session.send('Performance.getMetrics');
        const nodes = await piercedNodes(session);
        const { Nodes = Infinity, JSEventListeners = Infinity } = Object.fromEntries(metrics.map(({ name, value }) => [name, value]));
        return { nodes: Nodes, listeners: JSEventListeners, elements: { popovers: nodes.filter(isPopover).length, iframes: nodes.filter(({ nodeName }) => nodeName === 'IFRAME').length, shadowHosts: nodes.filter(({ shadowRoots = [] }) => shadowRoots.length > 0).length, frames: page.frames().length } };
    };
    await repeatCycle(2);
    const before = await measure();

    await repeatCycle(10);

    const after = await measure();
    expect(after.elements).toStrictEqual(before.elements);
    expect(after.listeners - before.listeners, 'JS event listener growth').toBeLessThanOrEqual(4);
    expect(after.nodes - before.nodes, 'DOM node growth').toBeLessThanOrEqual(4);
});

// --- [ZOOM]

([1, 1.5, 2] as const).forEach((zoomFactor) =>
    it(`holds the glass backdrop and the panel frame within 1px of each other at ${zoomFactor * 100}% page zoom`, async ({ page, context, extension, switcher }) => {
        await switcher.openTab('https://peer.test/', 'Peer');
        await switcher.open();
        await switcher.triggerAction();
        const session = await context.newCDPSession(page);

        await extension.setZoom(page, zoomFactor);

        await expect
            .poll(async () => {
                const nodes = await piercedNodes(session);
                const popover = nodes.find(isPopover);
                const [backdrop = [], frame = []] = await Promise.all(
                    [popover?.pseudoElements?.find(({ pseudoType }) => pseudoType === 'before'), popover && flatten(popover).find(({ nodeName }) => nodeName === 'IFRAME')].map((node) =>
                        node === undefined
                            ? Promise.resolve([])
                            : session
                                  .send('DOM.getBoxModel', { nodeId: node.nodeId })
                                  .then(({ model: { border } }) => border)
                                  .catch(() => []),
                    ),
                );
                return Array.match(
                    Array.zipWith(backdrop, frame, (one, other) => Math.abs(one - other)),
                    { onEmpty: () => Infinity, onNonEmpty: Array.max(Number.Order) },
                );
            })
            .toBeLessThanOrEqual(1);
    }),
);

// --- [APPEARANCE]

(
    [
        { feature: { name: 'prefers-reduced-transparency', value: 'reduce' }, expected: { opaque: true, backdropFilter: 'none', scrimBackdropFilter: 'none' } },
        { feature: { name: 'prefers-contrast', value: 'more' }, expected: { opaque: true, backdropFilter: 'none', borderStyle: 'solid' } },
        { feature: { name: 'forced-colors', value: 'active' }, expected: { opaque: true, backdropFilter: 'none', borderStyle: 'solid' } },
    ] as const
).forEach(({ feature, expected }) =>
    it(`paints opaque glass with no backdrop filter under ${feature.name}: ${feature.value}`, async ({ page, context, switcher }) => {
        await switcher.openTab('https://peer.test/', 'Peer');
        await switcher.open();
        const panel = await switcher.triggerAction();
        const sessions = await Promise.all([page, panel].map((target) => context.newCDPSession(target)));

        await Promise.all(sessions.map((session) => session.send('Emulation.setEmulatedMedia', { features: [feature] })));

        await expect
            .poll(async () => {
                const { backgroundColor, backdropFilter, borderStyle } = await switcher.glass();
                const scrimBackdropFilter = await panel
                    .locator('.card-caption')
                    .first()
                    .evaluate((scrim) => getComputedStyle(scrim, '::before').backdropFilter);
                return { opaque: (Result.getOrThrow(Color.parse(backgroundColor)).alpha ?? 1) === 1, backdropFilter, borderStyle, scrimBackdropFilter };
            })
            .toMatchObject(expected);
    }),
);

it('paints in an Incognito window under a light color scheme the glass and text it paints under a dark one', async ({ switcher }) => {
    const readColors = async (switcherPage: SwitcherPage, colorScheme: 'light' | 'dark') => {
        await switcherPage.page.emulateMedia({ colorScheme });
        const panel = await switcherPage.triggerAction();
        const text = await panel.locator('.query-input').evaluate((input) => getComputedStyle(input).color);
        const { backgroundImage } = await switcherPage.glass();
        await switcherPage.dismiss();
        return { text, backgroundImage };
    };
    await switcher.open();
    const light = await readColors(switcher, 'light');
    const dark = await readColors(switcher, 'dark');
    expect(dark, 'dark tones that differ from the light ones').not.toStrictEqual(light);
    const incognito = await switcher.openIncognito();

    expect(await readColors(incognito, 'light')).toStrictEqual(dark);
});

// --- [HOSTILE_PAGES]

it("draws the panel over a page whose Content-Security-Policy is default-src 'none'", async ({ switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open({ headers: { 'content-security-policy': "default-src 'none'" } });

    const panel = await switcher.triggerAction();

    await expect(SwitcherPage.selected(panel)).toHaveText('Peer');
});

it('draws the panel of a plain page on a page whose CSS unsets every element, sets every font to 5px, and hides and uppercases the root', async ({ switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open();
    const plainPanel = await switcher.triggerAction();
    const plain = await plainPanel.locator('.panel').evaluate(readSize);
    await switcher.dismiss();
    await switcher.open({
        url: 'https://hostile.test/',
        body: '<style>* { all: unset !important; font-size: 5px !important; line-height: 0.5 !important; letter-spacing: 8px !important; z-index: 2147483647 !important } html { font-size: 40px !important; visibility: hidden !important; text-transform: uppercase !important }</style><p>Hostile</p>',
    });

    const panel = await switcher.triggerAction();

    expect(await panel.locator('.panel').evaluate(readSize)).toStrictEqual(plain);
});

it('types into the query on a page whose capturing listeners stop and cancel every key', async ({ page, switcher }) => {
    await switcher.openTab('https://peer.test/', 'Peer');
    await switcher.open({ body: '<input aria-label="Input"><script>["keydown", "keyup"].forEach((type) => addEventListener(type, (event) => { event.stopImmediatePropagation(); event.preventDefault(); }, { capture: true }))</script>' });
    const panel = await switcher.pressShortcut();

    await page.keyboard.type('peer');

    await expect(panel.locator('.query-input')).toHaveValue('peer');
});
