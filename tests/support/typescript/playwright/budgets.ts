import { type CDPSession, expect, type Frame, type Page } from '@playwright/test';
import { Array, Cause, Effect, Number, UndefinedOr } from 'effect';
import type { Extension } from '#/playwright/extension';

// --- [TYPES] ---------------------------------------------------------------------------

interface NoLeakOptions {
    readonly cycles?: number;
    readonly command?: string;
    readonly step?: (cycle: number) => Promise<void>;
    readonly maxHeapDeltaBytes?: number;
}

interface DomNode {
    readonly nodeId: number;
    readonly nodeName: string;
    readonly attributes?: readonly string[];
    readonly children?: readonly DomNode[];
    readonly shadowRoots?: readonly DomNode[];
    readonly pseudoElements?: readonly DomNode[];
    readonly pseudoType?: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMPOSITOR_PROPERTIES = new Set(['transform', 'translate', 'scale', 'rotate', 'opacity', 'filter', 'clip-path', 'clipPath']);
const DEFAULT_CYCLES = 20;
const DEFAULT_MAX_HEAP_DELTA = 12 * 1024 * 1024;
const MAX_LEAK_DELTA = 4;
const DEFAULT_ZOOMS = [1, 1.5, 2] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const walkDom = (node: DomNode): readonly DomNode[] => [node, ...(node.children ?? []).flatMap(walkDom), ...(node.shadowRoots ?? []).flatMap(walkDom), ...(node.pseudoElements ?? []).flatMap(walkDom)];

const hasAttr = (node: DomNode, name: string): boolean => (node.attributes ?? []).some((value, index) => index % 2 === 0 && value === name);

const quadRect = (quad: readonly number[]) => {
    const xs: readonly [number, number, number, number] = [quad[0] ?? 0, quad[2] ?? 0, quad[4] ?? 0, quad[6] ?? 0];
    const ys: readonly [number, number, number, number] = [quad[1] ?? 0, quad[3] ?? 0, quad[5] ?? 0, quad[7] ?? 0];
    const x = Array.min(xs, Number.Order);
    const y = Array.min(ys, Number.Order);
    return { x, y, width: Array.max(xs, Number.Order) - x, height: Array.max(ys, Number.Order) - y };
};

const pageCdp = (page: Page) =>
    Effect.acquireRelease(
        Effect.promise(() => page.context().newCDPSession(page)),
        (cdp) => Effect.ignoreCause(Effect.promise(() => cdp.detach())),
    );

const piercedDom = (session: CDPSession) => Effect.promise(() => session.send('DOM.getDocument', { depth: -1, pierce: true })).pipe(Effect.map(({ root }) => walkDom(root)));

const measurePage = Effect.fnUntraced(function* (page: Page, session: CDPSession) {
    yield* Effect.promise(() => session.send('HeapProfiler.collectGarbage'));
    yield* Effect.promise(() => session.send('HeapProfiler.collectGarbage'));
    const [{ usedSize }, { metrics }, nodes] = yield* Effect.all([Effect.promise(() => session.send('Runtime.getHeapUsage')), Effect.promise(() => session.send('Performance.getMetrics')), piercedDom(session)]);
    const metric = (name: string) => metrics.find((entry) => entry.name === name)?.value ?? 0;
    return {
        usedSize,
        nodes: metric('Nodes'),
        listeners: metric('JSEventListeners'),
        popovers: nodes.filter((node) => hasAttr(node, 'popover')).length,
        iframes: nodes.filter(({ nodeName }) => nodeName === 'IFRAME').length,
        shadowHosts: nodes.filter(({ shadowRoots }) => (shadowRoots?.length ?? 0) > 0).length,
        frames: page.frames().length,
    };
});

const waitFrames = (page: Page) =>
    Effect.promise(() =>
        page.evaluate(() => {
            const { promise, resolve } = Promise.withResolvers<void>();
            requestAnimationFrame(() => {
                requestAnimationFrame(() => {
                    resolve();
                });
            });
            return promise;
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Budgets = {
    assertZeroCls: (page: Page, action?: () => Promise<unknown>) =>
        Effect.gen(function* () {
            yield* Effect.promise(() =>
                page.evaluate(() => {
                    const total = [0];
                    const observer = new PerformanceObserver((list) => {
                        total[0] = (total[0] ?? 0) + list.getEntries().reduce((sum, entry) => sum + ('value' in entry && typeof entry.value === 'number' ? entry.value : 0), 0);
                    });
                    observer.observe({ type: 'layout-shift', buffered: true });
                    Reflect.set(globalThis, Symbol.for('@rasm/testing/cls'), { observer, total });
                }),
            );
            if (action !== undefined) {
                yield* Effect.promise(action);
            }
            yield* waitFrames(page);
            const total = yield* Effect.promise(() =>
                page.evaluate(() => {
                    const key = Symbol.for('@rasm/testing/cls');
                    const state: unknown = Reflect.get(globalThis, key);
                    Reflect.deleteProperty(globalThis, key);
                    if (typeof state !== 'object' || state === null || !('observer' in state) || !('total' in state)) {
                        return 0;
                    }
                    const { observer, total: sum } = state;
                    const extra = observer instanceof PerformanceObserver ? observer.takeRecords().reduce((acc, entry) => acc + ('value' in entry && typeof entry.value === 'number' ? entry.value : 0), 0) : 0;
                    if (observer instanceof PerformanceObserver) {
                        observer.disconnect();
                    }
                    return (globalThis.Array.isArray(sum) && typeof sum[0] === 'number' ? sum[0] : 0) + extra;
                }),
            );
            expect(total, 'cumulative layout shift').toBe(0);
        }).pipe(Effect.runPromise),

    assertCompositorOnly: (target: Page | Frame) =>
        Effect.gen(function* () {
            const animated = yield* Effect.promise(() =>
                target.evaluate(() => {
                    const meta = new Set(['offset', 'computedOffset', 'easing', 'composite']);
                    return document
                        .getAnimations()
                        .flatMap((animation) => [
                            ...(animation instanceof CSSTransition ? [animation.transitionProperty] : []),
                            ...(animation.effect instanceof KeyframeEffect ? animation.effect.getKeyframes().flatMap((frame) => Reflect.ownKeys(frame).flatMap((property) => (typeof property === 'string' && !meta.has(property) ? [property] : []))) : []),
                        ]);
                }),
            );
            const violations = Array.dedupe(animated).filter((property) => !COMPOSITOR_PROPERTIES.has(property));
            expect(violations, `non-compositor animated properties: ${violations.join(', ')}`).toEqual([]);
        }).pipe(Effect.runPromise),

    assertNoLeak: (page: Page, extension: Extension, options?: number | NoLeakOptions) =>
        Effect.gen(function* () {
            const config: NoLeakOptions = typeof options === 'number' ? { cycles: options } : (options ?? {});
            const cycles = config.cycles ?? DEFAULT_CYCLES;
            const maxHeapDeltaBytes = config.maxHeapDeltaBytes ?? DEFAULT_MAX_HEAP_DELTA;
            const commandName = yield* UndefinedOr.match(config.command, {
                onDefined: Effect.succeed,
                onUndefined: () => Effect.promise(() => extension.worker.evaluate(() => browser.commands.getAll().then((list) => list.find(({ name }) => name !== undefined && name !== '_execute_action')?.name ?? ''))),
            });
            const runCycle = (index: number) =>
                UndefinedOr.match(config.step, {
                    onDefined: (step) => Effect.promise(() => step(index)),
                    onUndefined: Effect.fnUntraced(function* () {
                        yield* Effect.promise(() => extension.command(commandName, page));
                        yield* Effect.promise(() =>
                            expect
                                .poll(
                                    () =>
                                        page
                                            .frames()
                                            .find((candidate) => candidate.url().startsWith('chrome-extension://'))
                                            ?.evaluate(() => document.hasFocus())
                                            .catch(() => false) ?? false,
                                )
                                .toBe(true),
                        );
                        yield* Effect.promise(() => extension.command(commandName, page));
                        yield* Effect.promise(() => page.keyboard.press('Escape'));
                        yield* Effect.promise(() => expect.poll(() => page.frames().some((frame) => frame.url().startsWith('chrome-extension://'))).toBe(false));
                    }),
                });
            const session = yield* pageCdp(page);
            yield* Effect.all([Effect.promise(() => session.send('Performance.enable')), Effect.promise(() => session.send('HeapProfiler.enable'))], { discard: true });
            yield* Effect.forEach([0, 1], runCycle, { discard: true });
            const before = yield* measurePage(page, session);
            yield* Effect.forEach(Array.range(1, cycles), runCycle, { discard: true });
            yield* waitFrames(page);
            const after = yield* measurePage(page, session);
            expect(after.popovers, 'leaked [popover] elements').toBe(before.popovers);
            expect(after.iframes, 'leaked <iframe> elements').toBe(before.iframes);
            expect(after.shadowHosts, 'leaked shadow hosts').toBe(before.shadowHosts);
            expect(after.frames, 'leaked frames').toBe(before.frames);
            expect(after.usedSize - before.usedSize, `JS heap delta across ${cycles} cycles`).toBeLessThanOrEqual(maxHeapDeltaBytes);
            expect(after.listeners - before.listeners, `JS event listener delta across ${cycles} cycles`).toBeLessThanOrEqual(MAX_LEAK_DELTA);
            expect(after.nodes - before.nodes, `DOM node delta across ${cycles} cycles`).toBeLessThanOrEqual(MAX_LEAK_DELTA);
        }).pipe(Effect.scoped, Effect.runPromise),

    assertZoomAlignment: (page: Page, zooms: readonly number[] = DEFAULT_ZOOMS) =>
        Effect.gen(function* () {
            const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
            const worker = yield* Array.head(page.context().serviceWorkers()).pipe(Effect.fromOption(() => new Cause.UnknownError(page.url(), 'No active extension service worker found on page context')));
            yield* Effect.promise(() => page.bringToFront());
            const tabId = yield* Effect.promise(() => worker.evaluate(() => browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([tab]) => tab?.id ?? browser.tabs.TAB_ID_NONE)));
            const setZoom = (level: number) => Effect.promise(() => worker.evaluate(([id, at]) => browser.tabs.setZoomSettings(id, { scope: 'per-tab' }).then(() => browser.tabs.setZoom(id, at)), [tabId, level] as const));
            yield* Effect.acquireRelease(Effect.void, () => Effect.ignoreCause(setZoom(1)));
            const session = yield* pageCdp(page);
            yield* Effect.forEach(
                zooms,
                (level) =>
                    Effect.gen(function* () {
                        yield* setZoom(level);
                        yield* Effect.promise(() => expect.poll(() => worker.evaluate((id) => browser.tabs.getZoom(id), tabId)).toBeCloseTo(level, 2));
                        yield* Effect.promise(() =>
                            expect
                                .poll(
                                    () =>
                                        runPromise(
                                            piercedDom(session).pipe(
                                                Effect.flatMap((nodes) => {
                                                    const popover = nodes.find((node) => hasAttr(node, 'popover'));
                                                    const beforeNode = popover?.pseudoElements?.find(({ pseudoType }) => pseudoType === 'before');
                                                    const iframeNode = popover === undefined ? undefined : walkDom(popover).find(({ nodeName }) => nodeName === 'IFRAME');
                                                    if (beforeNode === undefined || iframeNode === undefined) {
                                                        return Effect.succeed(globalThis.Number.POSITIVE_INFINITY);
                                                    }
                                                    return Effect.all([Effect.tryPromise({ try: () => session.send('DOM.getBoxModel', { nodeId: beforeNode.nodeId }), catch: () => null }), Effect.tryPromise({ try: () => session.send('DOM.getBoxModel', { nodeId: iframeNode.nodeId }), catch: () => null })]).pipe(
                                                        Effect.map(([beforeBox, iframeBox]) => {
                                                            const before = quadRect(beforeBox.model.border);
                                                            const iframe = quadRect(iframeBox.model.border);
                                                            return iframe.width > 0 && iframe.height > 0 ? Math.max(Math.abs(before.x - iframe.x), Math.abs(before.y - iframe.y), Math.abs(before.width - iframe.width), Math.abs(before.height - iframe.height)) : globalThis.Number.POSITIVE_INFINITY;
                                                        }),
                                                        Effect.orElseSucceed(() => globalThis.Number.POSITIVE_INFINITY),
                                                    );
                                                }),
                                            ),
                                        ),
                                    { message: `monolith/iframe alignment delta at zoom ${level}` },
                                )
                                .toBeLessThanOrEqual(1),
                        );
                    }),
                { discard: true },
            );
        }).pipe(Effect.scoped, Effect.runPromise),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Budgets };
