import { type CDPSession, expect, type Frame, type Page } from '@playwright/test';
import { layoutShift } from '@rasm/testing/playwright/layout-shift';
import { Array, Effect, Number, Schema } from 'effect';
import { it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMPOSITED = new Set(['transform', 'translate', 'scale', 'rotate', 'opacity', 'filter', 'clip-path', 'clipPath']);

// --- [MODELS] --------------------------------------------------------------------------

const decodeProperties = Schema.decodeUnknownSync(Schema.Array(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextFrames = (target: Page | Frame) =>
    target.evaluate(() => {
        const { promise, resolve } = Promise.withResolvers<void>();
        requestAnimationFrame(() => {
            requestAnimationFrame(() => {
                resolve();
            });
        });
        return promise;
    });

const flattened = <N extends { readonly children?: readonly N[]; readonly shadowRoots?: readonly N[]; readonly pseudoElements?: readonly N[] }>(node: N): readonly N[] => [node, ...[node.children, node.shadowRoots, node.pseudoElements].flatMap((nested = []) => nested.flatMap(flattened))];

const piercedNodes = (session: CDPSession) => session.send('DOM.getDocument', { depth: -1, pierce: true }).then(({ root }) => flattened(root));

const isPopover = ({ attributes = [] }: { readonly attributes?: readonly string[] }) => attributes.some((name, index) => index % 2 === 0 && name === 'popover');

// --- [COMPOSITION] ---------------------------------------------------------------------

it('keeps the host page layout stable during open, step, and dismiss', async ({ page, origins, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://cls-peer.example/', 'CLS Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const shift = await layoutShift(page, async () => {
        await openOverlay(page);
        await page.keyboard.press('ArrowRight');
        await dismissOverlay(page);
    });

    expect(shift).toBe(0);
});

it('animates only compositor properties while stepping cards', async ({ context, page, origins, openSite, openOverlay }) => {
    await openSite('https://anim-1.example/', 'Anim One');
    await openSite('https://anim-2.example/', 'Anim Two');
    await openSite('https://anim-3.example/', 'Anim Three');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    await expect.poll(() => panel.evaluate(() => document.getAnimations().length)).toBe(0);
    const session = await context.newCDPSession(panel);
    const started = new Map<string, string>();
    session.on('Animation.animationStarted', ({ animation: { id, type, name } }) => {
        started.set(id, type === 'CSSTransition' ? name : '');
    });
    await session.send('Animation.enable');

    await page.keyboard.press('ArrowRight');

    await expect.poll(() => started.size).toBeGreaterThan(0);
    await nextFrames(panel);
    const animated = await Promise.all(
        [...started].map(([animationId, transitioned]) =>
            transitioned === ''
                ? session
                      .send('Animation.resolveAnimation', { animationId })
                      .then(({ remoteObject: { objectId = '' } }) =>
                          session.send('Runtime.callFunctionOn', { objectId, returnByValue: true, functionDeclaration: "function () { return this.effect.getKeyframes().flatMap((frame) => Object.keys(frame).filter((name) => !['offset', 'computedOffset', 'easing', 'composite'].includes(name))); }" }),
                      )
                      .then(({ result }) => decodeProperties(result.value))
                      .catch(() => [])
                : Promise.resolve([transitioned]),
        ),
    );
    expect(animated.flat()).not.toHaveLength(0);
    expect(animated.flat().filter((property) => !COMPOSITED.has(property))).toStrictEqual([]);
});

it('leaks zero DOM nodes, frames, listeners, or unbounded heap across 20 cycles', async ({ context, page, origins, openSite, openOverlay, dismissOverlay }) => {
    await openSite('https://leak-peer.example/', 'Leak Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();
    const session = await context.newCDPSession(page);
    await session.send('Performance.enable');
    await session.send('HeapProfiler.enable');
    const cycled = (times: number) =>
        Effect.promise(async () => {
            const panel = await openOverlay(page);
            await panel.locator('.query-input').press('ArrowRight');
            await dismissOverlay(page);
        }).pipe(Effect.repeat({ times: times - 1 }), Effect.runPromise);
    const measured = async () => {
        await session.send('HeapProfiler.collectGarbage');
        await session.send('HeapProfiler.collectGarbage');
        const { usedSize } = await session.send('Runtime.getHeapUsage');
        const { metrics } = await session.send('Performance.getMetrics');
        const nodes = await piercedNodes(session);
        const { Nodes = Infinity, JSEventListeners = Infinity } = Object.fromEntries(metrics.map(({ name, value }) => [name, value]));
        return { heap: usedSize, nodes: Nodes, listeners: JSEventListeners, elements: { popovers: nodes.filter(isPopover).length, iframes: nodes.filter(({ nodeName }) => nodeName === 'IFRAME').length, shadowHosts: nodes.filter(({ shadowRoots = [] }) => shadowRoots.length > 0).length, frames: page.frames().length } };
    };
    await cycled(2);
    const before = await measured();

    await cycled(20);

    await nextFrames(page);
    const after = await measured();
    expect(after.elements).toStrictEqual(before.elements);
    expect(after.heap - before.heap, 'JS heap growth').toBeLessThanOrEqual(3 * 1024 * 1024);
    expect(after.listeners - before.listeners, 'JS event listener growth').toBeLessThanOrEqual(4);
    expect(after.nodes - before.nodes, 'DOM node growth').toBeLessThanOrEqual(4);
});

it('keeps monolith backdrop and iframe aligned within 1px across 100%, 150%, and 200% zoom', async ({ context, page, origins, extension, openSite, openOverlay }) => {
    await openSite('https://zoom-peer.example/', 'Zoom Peer');
    await page.goto(origins.url('/'));
    await page.bringToFront();
    await openOverlay(page, 'action');
    const worker = await extension.liveWorker();
    const session = await context.newCDPSession(page);

    await Effect.forEach(
        [1, 1.5, 2],
        (level) =>
            Effect.promise(async () => {
                await worker.evaluate(async (zoom) => {
                    const [tab] = await browser.tabs.query({ active: true, lastFocusedWindow: true });
                    await browser.tabs.setZoomSettings(tab?.id, { scope: 'per-tab' });
                    await browser.tabs.setZoom(tab?.id, zoom);
                }, level);
                await expect
                    .poll(
                        async () => {
                            const nodes = await piercedNodes(session);
                            const popover = nodes.find(isPopover);
                            const pair = [popover?.pseudoElements?.find(({ pseudoType }) => pseudoType === 'before'), popover && flattened(popover).find(({ nodeName }) => nodeName === 'IFRAME')];
                            const [backdrop = [], frame = []] = await Promise.all(
                                pair.map((node) =>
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
                        },
                        { message: `backdrop and iframe alignment at zoom ${level}` },
                    )
                    .toBeLessThanOrEqual(1);
            }),
        { discard: true },
    ).pipe(Effect.runPromise);
});
