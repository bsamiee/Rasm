import { assert, it, layer } from '@effect/vitest';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Effect, Exit, Fiber, Layer, Metric, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const query = new OperationMetrics({ name: 'query.duration', boundaries: { min: '100 millis', max: '1 second', precision: 0.2 }, count: { name: 'query.count', unit: '{query}' }, cardinalityLimits: { table: 2 }, attributes: { system: 'postgresql', pool: 'default' } });

const readMetrics = (attributes: Metric.Metric.AttributeSet) =>
    Effect.all([query.duration.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.pick(['count', 'sum']))), Metric.counter('query.count', { incremental: true, attributes: { unit: '{query}' } }).pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.get('count')))]);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { failure: 'a tagged error', cause: Cause.fail({ _tag: 'NotFound' }), expected: 'NotFound' },
    { failure: 'an error with a tagged reason', cause: Cause.fail({ _tag: 'RpcError', reason: { _tag: 'RateLimited' } }), expected: 'RateLimited' },
    { failure: 'a defect', cause: Cause.die(new TypeError('invalid')), expected: 'TypeError' },
    { failure: 'an error with an empty tag', cause: Cause.fail({ _tag: '' }), expected: '_OTHER' },
    { failure: 'an error without a name', cause: Cause.fail('failure'), expected: '_OTHER' },
    { failure: 'an interruption', cause: Cause.interrupt(1), expected: 'canceled' },
    { failure: 'an error beside an interruption', cause: Cause.combine(Cause.interrupt(1), Cause.fail({ _tag: 'NotFound' })), expected: 'NotFound' },
])('names $failure $expected', ({ cause, expected }) => {
    assert.strictEqual(OperationMetrics.errorType(cause), expected);
});

layer(
    Layer.sync(Metric.MetricRegistry, () => new Map()),
    { buildPerTest: true },
)('OperationMetrics', (suite) => {
    suite.effect(
        'records elapsed seconds under call attributes and returns the successful value',
        Effect.fnUntraced(function* () {
            const operation = yield* query.measure(Effect.sleep('250 millis').pipe(Effect.as('rows')), { pool: 'replica', table: 'orders' }).pipe(Effect.forkChild);
            yield* TestClock.adjust('250 millis');
            assert.deepStrictEqual([yield* Fiber.join(operation), yield* readMetrics({ system: 'postgresql', pool: 'replica', table: 'orders' }), yield* readMetrics({ system: 'postgresql', pool: 'default', table: 'orders' })], ['rows', [{ count: 1, sum: 0.25 }, 1], [{ count: 0, sum: 0 }, 0]]);
        }),
    );

    suite.effect(
        'records a failed operation by its error and keeps the failure',
        Effect.fnUntraced(function* () {
            const error = { _tag: 'Unavailable', host: 'primary' };
            const operation = yield* query.measure(Effect.delay(Effect.fail(error), '2 seconds')).pipe(Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            assert.deepStrictEqual([yield* Fiber.await(operation), yield* readMetrics({ system: 'postgresql', pool: 'default', 'error.type': 'Unavailable' })], [Exit.fail(error), [{ count: 1, sum: 2 }, 1]]);
        }),
    );

    suite.effect(
        'records an interrupted operation until its interruption',
        Effect.fnUntraced(function* () {
            const operation = yield* query.measure(Effect.never).pipe(Effect.forkChild);
            yield* TestClock.adjust('1 second');
            yield* Fiber.interrupt(operation);
            assert.deepStrictEqual(yield* readMetrics({ system: 'postgresql', pool: 'default', 'error.type': 'canceled' }), [{ count: 1, sum: 1 }, 1]);
        }),
    );

    suite.effect(
        'counts work without a duration under its outcome, apart from the durations',
        Effect.fnUntraced(function* () {
            yield* query.record('1 second', { table: 'orders' }, Exit.fail({ _tag: 'Refused' }));
            yield* query.record(undefined, { table: 'orders' }, Exit.fail({ _tag: 'Refused' }));
            assert.deepStrictEqual(yield* readMetrics({ system: 'postgresql', pool: 'default', table: 'orders', 'error.type': 'Refused' }), [{ count: 1, sum: 1 }, 2]);
        }),
    );

    suite.effect(
        'records a stream once, from its first pull to its end',
        Effect.fnUntraced(function* () {
            const pages = query.measure(Stream.make('first', 'second').pipe(Stream.mapEffect((page) => Effect.delay(Effect.succeed(page), '1 second'))));
            yield* TestClock.adjust('5 seconds');
            const operation = yield* pages.pipe(Stream.runCollect, Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            assert.deepStrictEqual(
                [yield* Fiber.join(operation), yield* readMetrics({ system: 'postgresql', pool: 'default' })],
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
                Effect.andThen(Effect.forEach(['orders', 'items', 'sales', 'returns', '_OTHER'], (table) => readMetrics({ system: 'postgresql', pool: 'default', table }).pipe(Effect.map(([, count]) => count)))),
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
