import { ExtensionEvents } from '@rasm/web-extension/events';
import { Array, Context, Deferred, Effect, Exit, Fiber, Logger, MutableRef, Ref, Schema, Scope, Stream } from 'effect';
import { expect, it } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const PositiveId = Schema.Int.check(Schema.isGreaterThan(0));

class Prefix extends Context.Service<Prefix, string>()('@rasm/test-web-extension/events.test/Prefix') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeEvent = <Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []>() => {
    const listeners = new Map<(...args: Args) => void, Extra>();
    const addCalls = MutableRef.make<readonly Extra[]>([]);
    return {
        event: {
            addListener: (callback: (...args: Args) => void, ...extra: Extra): void => {
                listeners.set(callback, extra);
                MutableRef.update(addCalls, Array.append(extra));
            },
            removeListener: (callback: (...args: Args) => void): void => {
                listeners.delete(callback);
            },
        },
        emit: (...args: Args): void => {
            [...listeners.keys()].forEach((listener) => listener(...args));
        },
        size: () => listeners.size,
        filters: () => MutableRef.get(addCalls),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('streams Chrome events with optional filters and detaches on stream end', async () => {
    const tabs = makeEvent<[tabId: number, url: string]>();
    const windows = makeEvent<[windowId: number], [filter?: { readonly windowTypes: readonly string[] }]>();

    const result = await Effect.gen(function* () {
        const tabFiber = yield* ExtensionEvents.stream(tabs.event).pipe(Stream.take(2), Stream.runCollect, Effect.forkScoped);
        const winFiber = yield* ExtensionEvents.stream(windows.event, { extra: [{ windowTypes: ['normal'] }] }).pipe(Stream.take(1), Stream.runCollect, Effect.forkScoped);
        yield* Effect.yieldNow;
        const activeCounts = { tabs: tabs.size(), windows: windows.size() };
        tabs.emit(1, 'https://a.test');
        tabs.emit(2, 'https://b.test');
        windows.emit(7);
        const receivedTabs = yield* Fiber.join(tabFiber);
        const receivedWindows = yield* Fiber.join(winFiber);
        return { activeCounts, detachedCounts: { tabs: tabs.size(), windows: windows.size() }, receivedTabs, receivedWindows, filters: windows.filters() };
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(result).toStrictEqual({
        activeCounts: { tabs: 1, windows: 1 },
        detachedCounts: { tabs: 0, windows: 0 },
        receivedTabs: [
            [1, 'https://a.test'],
            [2, 'https://b.test'],
        ],
        receivedWindows: [[7]],
        filters: [[{ windowTypes: ['normal'] }]],
    });
});

it('registers scoped sync and Effect handlers, isolates handler failures, and interrupts in-flight fibers on close', async () => {
    const clicks = makeEvent<[id: number]>();
    const hangs = makeEvent<[]>();
    const syncSource = makeEvent<[value: string], [filter?: { readonly tag: string }]>();
    const syncSeen = MutableRef.make<readonly string[]>([]);

    const result = await Effect.gen(function* () {
        const handled = yield* Ref.make<readonly string[]>([]);
        const started = yield* Deferred.make<void>();
        const interrupted = yield* Deferred.make<boolean>();
        const scope = yield* Scope.make();

        yield* ExtensionEvents.listen(
            syncSource.event,
            (value) => {
                MutableRef.update(syncSeen, Array.append(value));
            },
            { tag: 'main' },
        ).pipe(Effect.provideService(Scope.Scope, scope));
        yield* ExtensionEvents.handle(clicks.event, (id) =>
            Effect.gen(function* () {
                const prefix = yield* Prefix;
                const valid = yield* Schema.decodeEffect(PositiveId)(id);
                yield* Ref.update(handled, Array.append(`${prefix}:${valid}`));
            }),
        ).pipe(Effect.provideService(Prefix, 'tab'), Effect.provideService(Scope.Scope, scope), Effect.provide(Logger.layer([])));
        yield* ExtensionEvents.handle(hangs.event, () =>
            Deferred.succeed(started, undefined).pipe(
                Effect.andThen(Effect.never),
                Effect.onInterrupt(() => Deferred.succeed(interrupted, true)),
            ),
        ).pipe(Effect.provideService(Scope.Scope, scope), Effect.provide(Logger.layer([])));

        syncSource.emit('hello');
        clicks.emit(0);
        clicks.emit(1);
        hangs.emit();
        yield* Deferred.await(started);
        clicks.emit(2);
        yield* Effect.yieldNow;
        yield* Scope.close(scope, Exit.void);

        return { syncSeen: MutableRef.get(syncSeen), syncFilters: syncSource.filters(), handled: yield* Ref.get(handled), interrupted: yield* Deferred.await(interrupted), detached: { clicks: clicks.size(), hangs: hangs.size(), sync: syncSource.size() } };
    }).pipe(Effect.runPromise);

    expect(result).toStrictEqual({ syncSeen: ['hello'], syncFilters: [[{ tag: 'main' }]], handled: ['tab:1', 'tab:2'], interrupted: true, detached: { clicks: 0, hangs: 0, sync: 0 } });
});

it('resolves ExtensionEvents.once on first emission and cleans up on interruption', async () => {
    const source = makeEvent<[code: string]>();
    const pending = makeEvent<[code: string]>();

    const result = await Effect.gen(function* () {
        const waiting = yield* Effect.forkChild(ExtensionEvents.once(source.event));
        const cancelling = yield* Effect.forkChild(ExtensionEvents.once(pending.event));
        yield* Effect.yieldNow;
        const before = { source: source.size(), pending: pending.size() };
        source.emit('ready');
        yield* Fiber.interrupt(cancelling);
        const value = yield* Fiber.join(waiting);
        return { before, value, after: { source: source.size(), pending: pending.size() } };
    }).pipe(Effect.runPromise);

    expect(result).toStrictEqual({ before: { source: 1, pending: 1 }, value: ['ready'], after: { source: 0, pending: 0 } });
});

it('forwards bufferSize and strategy options on ExtensionEvents.stream', async () => {
    const source = makeEvent<[value: number]>();
    const dropped = await Effect.gen(function* () {
        const fiber = yield* ExtensionEvents.stream(source.event, { bufferSize: 2, strategy: 'dropping' }).pipe(Stream.take(2), Stream.runCollect, Effect.forkScoped);
        yield* Effect.yieldNow;
        [1, 2, 3, 4].forEach((value) => source.emit(value));
        return yield* Fiber.join(fiber);
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(dropped).toStrictEqual([[1], [2]]);
});
