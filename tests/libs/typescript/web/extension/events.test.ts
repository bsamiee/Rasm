import { assert, describe, it } from '@effect/vitest';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Context, Deferred, Effect, Fiber, Logger, Queue, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Window extends Context.Service<Window, number>()('@rasm/test-web-extension/events.test/Window') {}

// --- [FIXTURES] ------------------------------------------------------------------------

class ChromeEvent<Args extends readonly unknown[], Filter extends readonly unknown[] = readonly []> {
    readonly #listeners = new Map<(...args: Args) => void, Filter>();

    get filters() {
        return this.#listeners.values().toArray();
    }

    addListener(listener: (...args: Args) => void, ...filter: Filter) {
        this.#listeners.set(listener, filter);
    }

    removeListener(listener: (...args: Args) => void) {
        this.#listeners.delete(listener);
    }

    emit(...args: Args) {
        this.#listeners.keys().forEach((listener) => listener(...args));
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

describe('ExtensionEvents.stream', () => {
    it.effect(
        'emits the arguments of each event and stops listening when it ends',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[tab: number, url: string]>();
            const collected = yield* ExtensionEvents.stream(event).pipe(Stream.take(2), Stream.runCollect, Effect.forkChild({ startImmediately: true }));
            event.emit(1, 'https://a.test');
            event.emit(2, 'https://b.test');
            assert.deepStrictEqual(yield* Fiber.join(collected), [
                [1, 'https://a.test'],
                [2, 'https://b.test'],
            ]);
            assert.deepStrictEqual(event.filters, []);
        }),
    );

    it.effect(
        'listens through the filter it is given',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[window: number], [filter?: { readonly windowTypes: readonly string[] }]>();
            yield* ExtensionEvents.stream(event, { extra: [{ windowTypes: ['normal'] }] }).pipe(Stream.runDrain, Effect.forkChild({ startImmediately: true }));
            assert.deepStrictEqual(event.filters, [[{ windowTypes: ['normal'] }]]);
        }),
    );

    it.effect(
        'drops events beyond a full dropping buffer',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[value: number]>();
            const delivered = yield* Queue.unbounded<number>();
            const collected = yield* ExtensionEvents.stream(event, { bufferSize: 2, strategy: 'dropping' }).pipe(
                Stream.tap(([value]) => Queue.offer(delivered, value)),
                Stream.take(3),
                Stream.runCollect,
                Effect.forkChild({ startImmediately: true }),
            );
            [1, 2, 3, 4].forEach((value) => event.emit(value));
            yield* Queue.take(delivered);
            yield* Queue.take(delivered);
            event.emit(5);
            assert.deepStrictEqual(yield* Fiber.join(collected), [[1], [2], [5]]);
        }),
    );
});

describe('ExtensionEvents.listen', () => {
    it.effect(
        'listens through its filter until its scope closes',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[tag: string], [filter: { readonly tag: string }]>();
            const heard = yield* Queue.unbounded<string>();
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* ExtensionEvents.listen(
                        event,
                        (tag) => {
                            Queue.offerUnsafe(heard, tag);
                        },
                        { tag: 'main' },
                    );
                    assert.deepStrictEqual(event.filters, [[{ tag: 'main' }]]);
                    event.emit('main');
                }),
            );
            event.emit('late');
            assert.deepStrictEqual(yield* Queue.clear(heard), ['main']);
        }),
    );
});

describe('ExtensionEvents.handle', () => {
    it.effect.each([
        { outcome: 'fails', handled: Effect.fail('refused') },
        { outcome: 'dies', handled: Effect.die(new Error('broken')) },
    ])(
        'handles the next event after a handler $outcome',
        Effect.fnUntraced(
            function* ({ handled }) {
                const event = new ChromeEvent<[id: number]>();
                const seen = yield* Queue.unbounded<number>();
                yield* ExtensionEvents.handle(event, (id) => (id === 1 ? handled : Queue.offer(seen, id)));
                event.emit(1);
                event.emit(2);
                assert.strictEqual(yield* Queue.take(seen), 2);
            },
            Effect.provide(Logger.layer([])),
        ),
    );

    it.effect(
        'runs handlers with the services of its caller',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[tab: number]>();
            const seen = yield* Queue.unbounded<readonly [window: number, tab: number]>();
            yield* ExtensionEvents.handle(event, (tab) => Effect.flatMap(Window, (window) => Queue.offer(seen, [window, tab]))).pipe(Effect.provideService(Window, 7));
            event.emit(2);
            assert.deepStrictEqual(yield* Queue.take(seen), [7, 2]);
        }),
    );

    it.effect(
        'interrupts running handlers and stops listening when its scope closes',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[]>();
            const [started, interrupted] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* ExtensionEvents.handle(event, () =>
                        Deferred.succeed(started, undefined).pipe(
                            Effect.andThen(Effect.never),
                            Effect.onInterrupt(() => Deferred.succeed(interrupted, undefined)),
                        ),
                    );
                    event.emit();
                    yield* Deferred.await(started);
                }),
            );
            yield* Deferred.await(interrupted);
            assert.deepStrictEqual(event.filters, []);
        }),
    );
});

describe('ExtensionEvents.once', () => {
    it.effect(
        'answers the first event alone',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[code: string]>();
            const answered = yield* Effect.forkChild(ExtensionEvents.once(event), { startImmediately: true });
            event.emit('ready');
            assert.deepStrictEqual(event.filters, []);
            event.emit('late');
            assert.deepStrictEqual(yield* Fiber.join(answered), ['ready']);
        }),
    );

    it.effect(
        'stops listening when interrupted',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[code: string]>();
            const waiting = yield* Effect.forkChild(ExtensionEvents.once(event), { startImmediately: true });
            assert.lengthOf(event.filters, 1);
            yield* Fiber.interrupt(waiting);
            assert.deepStrictEqual(event.filters, []);
        }),
    );
});
