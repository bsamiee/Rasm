import { assert, expect, it } from '@effect/vitest';
import { drainQueue } from '@rasm/web-hosting/drain-queue';
import { Clock, Duration, Effect, Fiber, Layer, Logger, Queue, Ref, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import { TestClock } from 'effect/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'works each delivery to its end however long it takes, goes past one that dies and works it again, and ends once the queue stays empty',
    Effect.fnUntraced(
        function* () {
            const warnings = yield* Queue.unbounded<unknown>();
            const handled = yield* Ref.make<readonly (readonly [string, number])[]>([]);
            const queue = yield* PersistedQueue.make({ name: 'drawings', schema: Schema.String });
            yield* Effect.forEach(['slow', 'broken', 'quick'], (id) => queue.offer(id, { id }));
            const drain = drainQueue(
                queue,
                (value, { attempts }) => Ref.update(handled, (earlier) => [...earlier, [value, attempts] as const]).pipe(Effect.andThen(value === 'slow' ? Effect.sleep('1 minute') : Effect.void), Effect.andThen(value === 'broken' && attempts === 1 ? Effect.die('Lost its sheet') : Effect.void)),
                { idle: '5 seconds' },
            ).pipe(Effect.provide(Logger.layer([Logger.map(Logger.formatStructured, ({ level, message }) => Queue.offerUnsafe(warnings, [level, message]))])));
            const ending = yield* Effect.forkChild(Effect.andThen(drain, Clock.currentTimeMillis));
            yield* TestClock.adjust('10 minutes');
            assert.deepStrictEqual(
                { ended: Duration.format(Duration.millis(yield* Fiber.join(ending))), handled: yield* Ref.get(handled) },
                {
                    ended: '1m 6s',
                    handled: [
                        ['slow', 1],
                        ['broken', 1],
                        ['quick', 1],
                        ['broken', 2],
                    ],
                },
            );

            expect(yield* Queue.clear(warnings)).toMatchObject([['WARN', { message: 'delivery broken, attempt 1: unavailable' }]]);
        },
        Effect.provide(PersistedQueue.layer.pipe(Layer.provide(PersistedQueue.layerStoreMemory))),
    ),
);
