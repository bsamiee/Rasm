import { assert, it } from '@effect/vitest';
import { drainQueue } from '@rasm/web-hosting/drain-queue';
import { Array, Effect, Fiber, Layer, Ref, Schema } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import { TestClock } from 'effect/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'finishes work that outlasts its wait for the next element, each once, and ends when the queue stays empty for that wait',
    Effect.fnUntraced(
        function* () {
            const queue = yield* PersistedQueue.make({ name: 'sheets', schema: Schema.String });
            const printed = yield* Ref.make(Array.empty<readonly [sheet: string, attempts: number]>());
            yield* Effect.forEach(['plan', 'section'], (sheet) => queue.offer(sheet), { discard: true });
            const draining = yield* Effect.forkChild(drainQueue(queue, (sheet, { attempts }) => Ref.update(printed, Array.append([sheet, attempts] as const)).pipe(Effect.delay('1 minute')), { idle: '5 seconds' }));
            yield* TestClock.adjust('2 minutes');
            assert.deepStrictEqual(yield* Ref.get(printed), [
                ['plan', 1],
                ['section', 1],
            ]);
            yield* TestClock.adjust('4999 millis');
            assert.isUndefined(draining.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            yield* Fiber.join(draining);
        },
        Effect.provide(Layer.provide(PersistedQueue.layer, PersistedQueue.layerStoreMemory)),
    ),
);
