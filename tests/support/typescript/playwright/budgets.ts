import { type CDPSession, expect, type Frame, type Page, type Worker } from '@playwright/test';
import { Array, Cause, Effect, Number, Option, Record, Schedule, UndefinedOr } from 'effect';
import type { Extension } from '#/playwright/extension';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMPOSITOR_PROPERTIES = new Set(['transform', 'translate', 'scale', 'rotate', 'opacity', 'filter', 'clip-path', 'clipPath']);
const DEFAULT_CYCLES = 20;
const DEFAULT_MAX_HEAP_DELTA = 3 * 1024 * 1024;
const MAX_LEAK_DELTA = 4;
const DEFAULT_ZOOMS = [1, 1.5, 2] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const walkDom = <
    N extends {
        readonly children?: readonly N[];
        readonly shadowRoots?: readonly N[];
        readonly pseudoElements?: readonly N[];
    },
>(
    node: N,
): readonly N[] => [node, ...(node.children ?? []).flatMap(walkDom), ...(node.shadowRoots ?? []).flatMap(walkDom), ...(node.pseudoElements ?? []).flatMap(walkDom)];

const hasAttr = (node: { readonly attributes?: readonly string[] }, name: string): boolean => (node.attributes ?? []).some((value, index) => index % 2 === 0 && value === name);

const quadRect = (quad: readonly number[]) => {
    const xs: readonly [number, number, number, number] = [quad[0] ?? 0, quad[2] ?? 0, quad[4] ?? 0, quad[6] ?? 0];
    const ys: readonly [number, number, number, number] = [quad[1] ?? 0, quad[3] ?? 0, quad[5] ?? 0, quad[7] ?? 0];
    const x = Array.min(xs, Number.Order);
    const y = Array.min(ys, Number.Order);
    return { x, y, width: Array.max(xs, Number.Order) - x, height: Array.max(ys, Number.Order) - y };
};

const pageCdp = (target: Page | Frame) =>
    Effect.acquireRelease(
        Effect.promise(() => ('page' in target ? target.page() : target).context().newCDPSession(target)),
        (cdp) => Effect.ignoreCause(Effect.promise(() => cdp.detach())),
    );

const piercedDom = (session: CDPSession) => Effect.promise(() => session.send('DOM.getDocument', { depth: -1, pierce: true })).pipe(Effect.map(({ root }) => walkDom(root)));

const measurePage = Effect.fnUntraced(function* (page: Page, session: CDPSession) {
    yield* Effect.promise(() => session.send('HeapProfiler.collectGarbage'));
    yield* Effect.promise(() => session.send('HeapProfiler.collectGarbage'));
    const [{ usedSize }, { metrics }, nodes] = yield* Effect.all([Effect.promise(() => session.send('Runtime.getHeapUsage')), Effect.promise(() => session.send('Performance.getMetrics')), piercedDom(session)]);
    const counters = yield* Effect.all(Record.map({ nodes: 'Nodes', listeners: 'JSEventListeners' }, (name) => Option.fromUndefinedOr(metrics.find((entry) => entry.name === name)?.value).pipe(Effect.fromOption(() => new Cause.NoSuchElementError(`Chromium reported no ${name} performance metric`)))));
    return {
        usedSize,
        ...counters,
        popovers: nodes.filter((node) => hasAttr(node, 'popover')).length,
        iframes: nodes.filter(({ nodeName }) => nodeName === 'IFRAME').length,
        shadowHosts: nodes.filter(({ shadowRoots }) => (shadowRoots?.length ?? 0) > 0).length,
        frames: page.frames().length,
    };
});

const measureAlignment = (session: CDPSession) =>
    piercedDom(session).pipe(
        Effect.flatMap((nodes) => {
            const popover = Array.findFirst(nodes, (node) => hasAttr(node, 'popover'));
            const beforeNode = Option.flatMap(popover, ({ pseudoElements }) => Array.findFirst(pseudoElements ?? [], ({ pseudoType }) => pseudoType === 'before'));
            const iframeNode = Option.flatMap(popover, (host) => Array.findFirst(walkDom(host), ({ nodeName }) => nodeName === 'IFRAME'));
            return Option.match(Option.all({ beforeNode, iframeNode }), {
                onNone: () => Effect.succeed(globalThis.Number.POSITIVE_INFINITY),
                onSome: ({ beforeNode: monolith, iframeNode: frame }) =>
                    Effect.all([Effect.tryPromise({ try: () => session.send('DOM.getBoxModel', { nodeId: monolith.nodeId }), catch: () => null }), Effect.tryPromise({ try: () => session.send('DOM.getBoxModel', { nodeId: frame.nodeId }), catch: () => null })]).pipe(
                        Effect.map(([beforeBox, iframeBox]) => {
                            const before = quadRect(beforeBox.model.border);
                            const iframe = quadRect(iframeBox.model.border);
                            return iframe.width > 0 && iframe.height > 0 ? Array.max([Math.abs(before.x - iframe.x), Math.abs(before.y - iframe.y), Math.abs(before.width - iframe.width), Math.abs(before.height - iframe.height)], Number.Order) : globalThis.Number.POSITIVE_INFINITY;
                        }),
                        Effect.orElseSucceed(() => globalThis.Number.POSITIVE_INFINITY),
                    ),
            });
        }),
    );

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
    assertStableLayout: (page: Page, action: () => Promise<unknown>) =>
        Effect.gen(function* () {
            const monitor = yield* Effect.acquireDisposable(
                Effect.promise(() =>
                    page.evaluateHandle(() => {
                        const entries = new Set<PerformanceEntry>();
                        const observer = new PerformanceObserver((list) => {
                            list.getEntries().forEach((entry) => {
                                entries.add(entry);
                            });
                        });
                        observer.observe({ type: 'layout-shift' });
                        return {
                            supported: PerformanceObserver.supportedEntryTypes.includes('layout-shift'),
                            total: () => [...entries, ...observer.takeRecords()].reduce((sum, entry) => sum + ('value' in entry && typeof entry.value === 'number' ? entry.value : 0), 0),
                            disconnect: () => observer.disconnect(),
                        };
                    }),
                ),
            );
            yield* Effect.addFinalizer(() => Effect.ignoreCause(Effect.promise(() => monitor.evaluate(({ disconnect }) => disconnect()))));
            yield* Effect.promise(action);
            yield* waitFrames(page);
            expect(yield* Effect.promise(() => monitor.evaluate(({ supported, total }) => ({ supported, score: total() }))), 'host page layout shift during the action').toEqual({ supported: true, score: 0 });
        }).pipe(Effect.scoped, Effect.runPromise),

    assertCompositorOnly: (target: Page | Frame, action: () => Promise<unknown>) =>
        Effect.gen(function* () {
            const session = yield* pageCdp(target);
            yield* Effect.acquireRelease(
                Effect.promise(async () => {
                    const original = await session.send('Animation.getPlaybackRate');
                    await session.send('Animation.setPlaybackRate', { playbackRate: 0.05 });
                    return original;
                }),
                (original) => Effect.ignoreCause(Effect.promise(() => session.send('Animation.setPlaybackRate', original))),
            );
            yield* Effect.promise(action);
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
            ).pipe(
                Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError('No animated properties were captured')),
                Effect.retry({ schedule: Schedule.spaced('25 millis'), times: 200 }),
            );
            const violations = Array.dedupe(animated).filter((property) => !COMPOSITOR_PROPERTIES.has(property));
            expect(violations, `non-compositor animated properties: ${violations.join(', ')}`).toStrictEqual([]);
        }).pipe(Effect.scoped, Effect.runPromise),

    assertNoLeak: (
        page: Page,
        extension: Extension,
        options?:
            | number
            | {
                  readonly cycles?: number;
                  readonly command?: string;
                  readonly dismissKey?: string;
                  readonly framePrefix?: string;
                  readonly step?: (cycle: number) => Promise<void>;
                  readonly maxHeapDeltaBytes?: number;
              },
    ) =>
        Effect.gen(function* () {
            const config = typeof options === 'number' ? { cycles: options } : (options ?? {});
            const cycles = config.cycles ?? DEFAULT_CYCLES;
            const maxHeapDeltaBytes = config.maxHeapDeltaBytes ?? DEFAULT_MAX_HEAP_DELTA;
            const dismissKey = config.dismissKey ?? 'Escape';
            const framePrefix = config.framePrefix ?? `chrome-extension://${extension.id}/`;
            const runCycle = yield* UndefinedOr.match(config.step, {
                onDefined: (step) => Effect.succeed((index: number) => Effect.promise(() => step(index))),
                onUndefined: () =>
                    UndefinedOr.match(config.command, {
                        onDefined: Effect.succeed,
                        onUndefined: () =>
                            Effect.promise(() => extension.liveWorker()).pipe(
                                Effect.flatMap((live) => Effect.promise(() => live.evaluate(() => browser.commands.getAll().then((list) => list.find(({ name }) => name !== undefined && name !== '_execute_action')?.name)))),
                                Effect.flatMap((found) => Option.fromUndefinedOr(found).pipe(Effect.fromOption(() => new Cause.UnknownError(extension.id, `Extension ${extension.id} declares no named command for assertNoLeak; pass options.command or options.step`)))),
                            ),
                    }).pipe(
                        Effect.map((commandName) =>
                            Effect.fnUntraced(function* () {
                                yield* Effect.promise(() => extension.command(commandName, page));
                                yield* Effect.promise(() =>
                                    expect
                                        .poll(
                                            () =>
                                                page
                                                    .frames()
                                                    .find((candidate) => candidate.url().startsWith(framePrefix))
                                                    ?.evaluate(() => document.hasFocus())
                                                    .catch(() => false) ?? false,
                                        )
                                        .toBe(true),
                                );
                                yield* Effect.promise(() => extension.command(commandName, page));
                                const dismiss = page.keyboard.down(dismissKey).catch(() => undefined);
                                yield* Effect.promise(() => expect.poll(() => page.frames().some((frame) => frame.url().startsWith(framePrefix))).toBe(false));
                                yield* Effect.promise(() => Promise.race([dismiss, Promise.resolve()]));
                                yield* Effect.promise(() => page.keyboard.up(dismissKey).catch(() => undefined));
                            }),
                        ),
                    ),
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

    assertZoomAlignment: (page: Page, target: Extension | Worker, zooms: readonly number[] = DEFAULT_ZOOMS) =>
        Effect.gen(function* () {
            const worker = yield* 'liveWorker' in target ? Effect.promise(() => target.liveWorker()) : Effect.succeed(target);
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
                        const delta = yield* measureAlignment(session).pipe(Effect.repeat({ until: (value) => value <= 1, schedule: Schedule.spaced('25 millis') }), Effect.timeoutOption('5 seconds'), Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => measureAlignment(session) })));
                        expect(delta, `monolith/iframe alignment delta at zoom ${level}`).toBeLessThanOrEqual(1);
                    }),
                { discard: true },
            );
        }).pipe(Effect.scoped, Effect.runPromise),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Budgets };
