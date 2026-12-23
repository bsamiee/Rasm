import { assert, it, layer } from '@effect/vitest';
import { Operation } from '@rasm/metrics/operation';
import { Cause, Effect, Exit, Fiber, Layer, Metric, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const query = Operation.make({ duration: Operation.duration('query.duration', { min: '100 millis', max: '1 second', precision: 0.35 }), count: Metric.counter('query.count', { incremental: true, attributes: { unit: '{query}' } }) }, { limits: { table: 2 }, attributes: { system: 'postgresql', pool: 'default' } });

const recorded = (attributes: Metric.Metric.AttributeSet) => Effect.all([query.duration.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.pick(['count', 'sum']))), query.count.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.get('count')))]);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { failure: 'a tagged error', cause: Cause.fail({ _tag: 'NotFound' }), options: undefined, expected: 'NotFound' },
    { failure: 'a defect', cause: Cause.die(new TypeError('invalid')), options: undefined, expected: 'TypeError' },
    { failure: 'an error with an empty tag', cause: Cause.fail({ _tag: '' }), options: undefined, expected: '_OTHER' },
    { failure: 'an error without a name', cause: Cause.fail('failure'), options: undefined, expected: '_OTHER' },
    { failure: 'an interruption', cause: Cause.interrupt(1), options: undefined, expected: 'canceled' },
    { failure: 'an error beside an interruption', cause: Cause.combine(Cause.interrupt(1), Cause.fail({ _tag: 'NotFound' })), options: undefined, expected: 'NotFound' },
    { failure: 'a reason error with unwrapReason enabled', cause: Cause.fail({ _tag: 'RpcError', reason: { _tag: 'RateLimited' } }), options: { unwrapReason: true }, expected: 'RateLimited' },
    { failure: 'a reason error with unwrapReason disabled', cause: Cause.fail({ _tag: 'RpcError', reason: { _tag: 'RateLimited' } }), options: undefined, expected: 'RpcError' },
    { failure: 'an interruption with a custom label', cause: Cause.interrupt(1), options: { interrupted: '_OTHER' }, expected: '_OTHER' },
])('names $failure $expected', ({ cause, options, expected }) => {
    assert.strictEqual(Operation.errorType(cause, options), expected);
});

layer(
    Layer.sync(Metric.MetricRegistry, () => new Map()),
    { buildPerTest: true },
)('operation metrics', (suite) => {
    suite.effect(
        'records elapsed seconds under call attributes and returns the successful value',
        Effect.fnUntraced(function* () {
            const operation = yield* query.measure(Effect.sleep('250 millis').pipe(Effect.as('rows')), { pool: 'replica', table: 'orders' }).pipe(Effect.forkChild);
            yield* TestClock.adjust('250 millis');
            assert.deepStrictEqual([yield* Fiber.join(operation), yield* recorded({ system: 'postgresql', pool: 'replica', table: 'orders' }), yield* recorded({ system: 'postgresql', pool: 'default', table: 'orders' })], ['rows', [{ count: 1, sum: 0.25 }, 1], [{ count: 0, sum: 0 }, 0]]);
        }),
    );

    suite.effect(
        'records a failed operation by its error and keeps the failure',
        Effect.fnUntraced(function* () {
            const error = { _tag: 'Unavailable', host: 'primary' };
            const operation = yield* query.measure(Effect.delay(Effect.fail(error), '2 seconds')).pipe(Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            assert.deepStrictEqual([yield* Fiber.await(operation), yield* recorded({ system: 'postgresql', pool: 'default', 'error.type': 'Unavailable' })], [Exit.fail(error), [{ count: 1, sum: 2 }, 1]]);
        }),
    );

    suite.effect(
        'records an interrupted operation until its interruption',
        Effect.fnUntraced(function* () {
            const operation = yield* query.measure(Effect.never).pipe(Effect.forkChild);
            yield* TestClock.adjust('1 second');
            yield* Fiber.interrupt(operation);
            assert.deepStrictEqual(yield* recorded({ system: 'postgresql', pool: 'default', 'error.type': 'canceled' }), [{ count: 1, sum: 1 }, 1]);
        }),
    );

    suite.effect(
        'records a stream once, from its first pull to its end',
        Effect.fnUntraced(function* () {
            const pages = query.measureStream(Stream.make('first', 'second').pipe(Stream.mapEffect((page) => Effect.delay(Effect.succeed(page), '1 second'))));
            yield* TestClock.adjust('5 seconds');
            const operation = yield* pages.pipe(Stream.runCollect, Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            assert.deepStrictEqual(
                [yield* Fiber.join(operation), yield* recorded({ system: 'postgresql', pool: 'default' })],
                [
                    ['first', 'second'],
                    [{ count: 1, sum: 2 }, 1],
                ],
            );
        }),
    );
});

it.effect(
    'caps table cardinality per metric registry and overflows past the limit into _OTHER',
    Effect.fnUntraced(function* () {
        const run = (tables: readonly string[]) =>
            Effect.forEach(tables, (table) => query.measure(Effect.void, { table }), { discard: true }).pipe(
                Effect.andThen(Effect.forEach(['orders', 'items', 'sales', 'returns', '_OTHER'], (table) => recorded({ system: 'postgresql', pool: 'default', table }).pipe(Effect.map(([, count]) => count)))),
                Effect.provideService(Metric.MetricRegistry, new Map()),
            );
        assert.deepStrictEqual(
            [yield* run(['orders', 'items', 'sales', 'returns', 'orders']), yield* run(['sales'])],
            [
                [2, 1, 0, 0, 2],
                [0, 0, 1, 0, 0],
            ],
        );
    }),
);
