import { describe, expect, it } from '@effect/vitest';
import { OperationMetrics } from '@rasm/telemetry/metrics/operation';
import { Cause, Duration, Effect, Exit, Fiber, Metric, Stream } from 'effect';
import { TestClock } from 'effect/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(OperationMetrics, () => {
    it.each([
        { cause: Cause.fail({ _tag: 'NotFound' }), expected: 'NotFound' },
        { cause: Cause.die(new TypeError('invalid')), expected: 'TypeError' },
        { cause: Cause.die(new RangeError('overflow')), expected: 'RangeError' },
        { cause: Cause.fail({ _tag: '' }), expected: '_OTHER' },
        { cause: Cause.fail('failure'), expected: '_OTHER' },
        { cause: Cause.interrupt(1), expected: 'canceled' },
    ])('classifies $expected', ({ cause, expected }) => {
        expect(OperationMetrics.errorType(cause)).toBe(expected);
    });

    it.effect('records elapsed monotonic seconds with the merged attributes and one operation count', () =>
        Effect.gen(function* () {
            const metric = OperationMetrics.make({
                duration: { name: 'operation.duration', boundaries: [0.1, 0.5, 1] },
                count: { name: 'operation.count' },
                attributes: { service: 'storage', overlap: 'default' },
            });
            const execution = yield* Effect.forkChild(metric.measure(Effect.sleep('250 millis').pipe(Effect.as('completed')), { overlap: 'call', item: 'photo' }));
            yield* TestClock.adjust('250 millis');

            expect(yield* Fiber.join(execution)).toBe('completed');

            const snapshot = yield* Metric.snapshot;

            expect(snapshot.find(({ id }) => id === 'operation.duration')).toMatchObject({ type: 'Histogram', attributes: { service: 'storage', overlap: 'call', item: 'photo' }, state: { count: 1, sum: 0.25, min: 0.25, max: 0.25 } });
            expect(snapshot.find(({ id }) => id === 'operation.count')).toMatchObject({ type: 'Counter', attributes: { service: 'storage', overlap: 'call', item: 'photo' }, state: { count: 1 } });
        }).pipe(Effect.provideService(Metric.MetricRegistry, new Map())),
    );

    it.effect('retains the original failure and labels its duration without requiring a counter', () =>
        Effect.gen(function* () {
            const metric = OperationMetrics.make({ duration: { name: 'operation.duration', boundaries: [1, 2] } });
            const error = { _tag: 'Unavailable', location: 'primary' };
            const execution = yield* Effect.forkChild(metric.measure(Effect.sleep('2 seconds').pipe(Effect.andThen(Effect.fail(error)))));
            yield* TestClock.adjust('2 seconds');

            expect(yield* Fiber.await(execution)).toStrictEqual(Exit.fail(error));
            expect(yield* Metric.snapshot).toMatchObject([{ id: 'operation.duration', type: 'Histogram', attributes: { 'error.type': 'Unavailable' }, state: { count: 1, sum: 2 } }]);
        }).pipe(Effect.provideService(Metric.MetricRegistry, new Map())),
    );

    it.effect('records cancellation once when an in-flight operation is interrupted', () =>
        Effect.gen(function* () {
            const metric = OperationMetrics.make({ duration: { name: 'operation.duration', boundaries: [1, 2] } });
            const execution = yield* Effect.forkChild(metric.measure(Effect.never));
            yield* TestClock.adjust('1 second');
            yield* Fiber.interrupt(execution);

            expect(yield* Metric.snapshot).toMatchObject([{ id: 'operation.duration', attributes: { 'error.type': 'canceled' }, state: { count: 1, sum: 1 } }]);
        }).pipe(Effect.provideService(Metric.MetricRegistry, new Map())),
    );

    it.effect('measures a stream at consumption rather than assembly and counts only once', () =>
        Effect.gen(function* () {
            const metric = OperationMetrics.make({ duration: { name: 'stream.duration', boundaries: [1, 2] }, count: { name: 'stream.count' } });
            const stream = metric.measureStream(Stream.fromEffect(Effect.sleep('1 second').pipe(Effect.as('first'))).pipe(Stream.concat(Stream.fromEffect(Effect.sleep('2 seconds').pipe(Effect.as('second'))))), { source: 'queue' });
            yield* TestClock.adjust('5 seconds');
            const execution = yield* stream.pipe(Stream.runCollect, Effect.forkChild);
            yield* TestClock.adjust('3 seconds');

            expect(yield* Fiber.join(execution)).toStrictEqual(['first', 'second']);

            const snapshot = yield* Metric.snapshot;

            expect(snapshot.find(({ id }) => id === 'stream.duration')).toMatchObject({ attributes: { source: 'queue' }, state: { count: 1, sum: 3 } });
            expect(snapshot.find(({ id }) => id === 'stream.count')).toMatchObject({ attributes: { source: 'queue' }, state: { count: 1 } });
        }).pipe(Effect.provideService(Metric.MetricRegistry, new Map())),
    );

    it.effect('uses OTel RPC duration boundaries with fractional seconds', () =>
        Effect.gen(function* () {
            const metric = OperationMetrics.make({ duration: { name: 'rpc.client.call.duration' } });
            yield* metric.record(Duration.millis(250), Exit.succeed(undefined));
            const entries = yield* Metric.snapshot;

            expect(entries).toMatchObject([{ id: 'rpc.client.call.duration', type: 'Histogram' }]);

            const histogram = entries.find((entry) => entry.type === 'Histogram');

            expect(histogram?.state.buckets).toContainEqual([0.0001, 0]);
            expect(histogram?.state.buckets).toContainEqual([0.1, 0]);
            expect(histogram?.state.buckets).toContainEqual([0.25, 1]);
            expect(histogram?.state.buckets).toContainEqual([60, 1]);
        }).pipe(Effect.provideService(Metric.MetricRegistry, new Map())),
    );
});
