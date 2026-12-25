import { assert, describe, it } from '@effect/vitest';
import { listen } from '@rasm/web-extension/listen';
import { Context, Deferred, Effect, Logger, MutableRef, Queue } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Window extends Context.Service<Window, number>()('@rasm/test-web-extension/listen.test/Window') {}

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

describe(listen, () => {
    it.effect(
        'hears events through its filter until its scope closes, in the order they arrive',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[tag: string], [filter: { readonly tag: string }]>();
            const received = yield* Queue.unbounded<string>();
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* listen(event, (tag) => Queue.offer(received, tag), { tag: 'main' });
                    assert.deepStrictEqual(event.filters, [[{ tag: 'main' }]]);
                    event.emit('first');
                    event.emit('second');
                }),
            );
            event.emit('late');
            assert.deepStrictEqual(yield* Queue.clear(received), ['first', 'second']);
        }),
    );

    it.effect(
        'starts its handler before the event returns, while Chrome still grants the gesture behind it',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[]>();
            const gesture = MutableRef.make('none');
            yield* listen(event, () => Effect.sync(() => MutableRef.set(gesture, 'granted')));
            event.emit();
            assert.strictEqual(MutableRef.get(gesture), 'granted');
        }),
    );

    it.effect.each([
        { outcome: 'fails', handled: Effect.fail('refused') },
        { outcome: 'dies', handled: Effect.die(new Error('broken')) },
    ])(
        'handles the next event after a handler $outcome',
        Effect.fnUntraced(
            function* ({ handled }) {
                const event = new ChromeEvent<[id: number]>();
                const received = yield* Queue.unbounded<number>();
                yield* listen(event, (id) => (id === 1 ? handled : Queue.offer(received, id)));
                event.emit(1);
                event.emit(2);
                assert.strictEqual(yield* Queue.take(received), 2);
            },
            Effect.provide(Logger.layer([])),
        ),
    );

    it.effect(
        'runs handlers with the services of its caller',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[tab: number]>();
            const received = yield* Queue.unbounded<readonly [window: number, tab: number]>();
            yield* listen(event, (tab) => Effect.flatMap(Window, (window) => Queue.offer(received, [window, tab]))).pipe(Effect.provideService(Window, 7));
            event.emit(2);
            assert.deepStrictEqual(yield* Queue.take(received), [7, 2]);
        }),
    );

    it.effect(
        'interrupts running handlers and stops listening when its scope closes',
        Effect.fnUntraced(function* () {
            const event = new ChromeEvent<[]>();
            const [started, interrupted] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* listen(event, () =>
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
