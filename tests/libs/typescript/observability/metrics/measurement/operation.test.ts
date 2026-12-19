import { assert, it } from '@effect/vitest';
import { Boundaries } from '@rasm/metrics/measurement/boundaries';
import { Instrument } from '@rasm/metrics/measurement/instrument';
import { Operation } from '@rasm/metrics/measurement/operation';
import { Unit } from '@rasm/metrics/measurement/unit';
import { Array, Cause, Effect, Exit, Fiber, Metric, Schema, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';

// --- [MODELS] --------------------------------------------------------------------------

const QueryAttributes = Schema.Struct({
    pool: Schema.optionalKey(Schema.Literals(['default', 'replica'])),
    table: Schema.optionalKey(Instrument.capped(Schema.NonEmptyString, { max: 16 })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const query = Operation.make({
    duration: { name: 'query.duration', boundaries: Boundaries.logarithmic({ min: 0.1, max: 1, precision: 0.35 }) },
    count: { name: 'query.count', unit: Unit.count('query') },
    attributes: QueryAttributes,
    fixedAttributes: { system: 'postgresql', pool: 'default' },
});

const recorded = (attributes: Metric.Metric.AttributeSet) => Effect.all([query.duration.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.pick(['count', 'sum']))), query.count.pipe(Metric.withAttributes(attributes), Metric.value, Effect.map(Struct.get('count')))]);

// --- [COMPOSITION] ---------------------------------------------------------------------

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

it.effect(
    'caps table cardinality per metric registry and overflows past the limit into _OTHER',
    Effect.fnUntraced(function* () {
        const firstRegistry = yield* Effect.forEach(
            Array.makeBy(17, (index) => `table-${index}`),
            (table) => query.measure(Effect.void, { table }),
            { discard: true },
        ).pipe(
            Effect.andThen(
                Effect.all({
                    admitted: recorded({ system: 'postgresql', pool: 'default', table: 'table-0' }),
                    rejected: recorded({ system: 'postgresql', pool: 'default', table: 'table-16' }),
                    overflow: recorded({ system: 'postgresql', pool: 'default', table: '_OTHER' }),
                }),
            ),
            Effect.provideService(Metric.MetricRegistry, new Map()),
        );
        const secondRegistry = yield* query.measure(Effect.void, { table: 'table-16' }).pipe(
            Effect.andThen(recorded({ system: 'postgresql', pool: 'default', table: 'table-16' })),
            Effect.provideService(Metric.MetricRegistry, new Map()),
        );
        assert.deepStrictEqual(firstRegistry, { admitted: [{ count: 1, sum: 0 }, 1], rejected: [{ count: 0, sum: 0 }, 0], overflow: [{ count: 1, sum: 0 }, 1] });
        assert.deepStrictEqual(secondRegistry, [{ count: 1, sum: 0 }, 1]);
    }),
);
