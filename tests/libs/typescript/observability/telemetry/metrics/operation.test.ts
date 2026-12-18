import { assert, it } from '@effect/vitest';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Effect, Exit, Fiber, Metric, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const query = OperationMetrics.make({ duration: { name: 'query.duration', boundaries: [0.1, 0.5, 1] }, count: { name: 'query.count' }, attributes: { system: 'postgresql', pool: 'default' } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const recorded = (attributes: Metric.Metric.AttributeSet) => Effect.all([query.duration.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.pick(['count', 'sum']))), query.count.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.get('count')))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { failure: 'a tagged error', cause: Cause.fail({ _tag: 'NotFound' }), expected: 'NotFound' },
    { failure: 'a defect', cause: Cause.die(new TypeError('invalid')), expected: 'TypeError' },
    { failure: 'an error with an empty tag', cause: Cause.fail({ _tag: '' }), expected: '_OTHER' },
    { failure: 'an error without a name', cause: Cause.fail('failure'), expected: '_OTHER' },
    { failure: 'an interruption', cause: Cause.interrupt(1), expected: 'canceled' },
    { failure: 'an error beside an interruption', cause: Cause.combine(Cause.interrupt(1), Cause.fail({ _tag: 'NotFound' })), expected: 'NotFound' },
])('names $failure $expected', ({ cause, expected }) => {
    assert.strictEqual(OperationMetrics.errorType(cause), expected);
});

it.effect(
    'records the seconds of an operation under its attributes, those of the call first',
    Effect.fnUntraced(
        function* () {
            const operation = yield* query.measure(Effect.sleep('250 millis').pipe(Effect.as('rows')), { pool: 'replica', table: 'orders' }).pipe(Effect.forkChild);
            yield* TestClock.adjust('250 millis');
            assert.strictEqual(yield* Fiber.join(operation), 'rows');
            assert.deepStrictEqual(yield* recorded({ system: 'postgresql', pool: 'replica', table: 'orders' }), [{ count: 1, sum: 0.25 }, 1]);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'records a failed operation by its error and keeps the failure',
    Effect.fnUntraced(
        function* () {
            const error = { _tag: 'Unavailable', host: 'primary' };
            const operation = yield* query.measure(Effect.delay(Effect.fail(error), '2 seconds')).pipe(Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            assert.deepStrictEqual(yield* Fiber.await(operation), Exit.fail(error));
            assert.deepStrictEqual(yield* recorded({ system: 'postgresql', pool: 'default', 'error.type': 'Unavailable' }), [{ count: 1, sum: 2 }, 1]);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'records an interrupted operation until its interruption',
    Effect.fnUntraced(
        function* () {
            const operation = yield* query.measure(Effect.never).pipe(Effect.forkChild);
            yield* TestClock.adjust('1 second');
            yield* Fiber.interrupt(operation);
            assert.deepStrictEqual(yield* recorded({ system: 'postgresql', pool: 'default', 'error.type': 'canceled' }), [{ count: 1, sum: 1 }, 1]);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'records a stream once, from its first pull to its end',
    Effect.fnUntraced(
        function* () {
            const pages = query.measureStream(Stream.make('first', 'second').pipe(Stream.mapEffect((page) => Effect.delay(Effect.succeed(page), '1 second'))));
            yield* TestClock.adjust('5 seconds');
            const operation = yield* pages.pipe(Stream.runCollect, Effect.forkChild);
            yield* TestClock.adjust('2 seconds');
            assert.deepStrictEqual(yield* Fiber.join(operation), ['first', 'second']);
            assert.deepStrictEqual(yield* recorded({ system: 'postgresql', pool: 'default' }), [{ count: 1, sum: 2 }, 1]);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
