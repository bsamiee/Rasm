import { constants, PerformanceObserver } from 'node:perf_hooks';
import process from 'node:process';
import { getHeapSpaceStatistics, queryObjects } from 'node:v8';
import { assert, it } from '@effect/vitest';
import { METRIC_V8JS_GC_DURATION } from '@opentelemetry/semantic-conventions/incubating';
import { Operation } from '@rasm/metrics/operation';
import { RuntimeMetrics } from '@rasm/metrics/runtime.node';
import { Series } from '@rasm/metrics/series';
import { Array, Effect, Layer, Match, Metric, Number, Predicate, Record, Schedule, Schema, Struct } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const collected = Effect.map(Metric.snapshot, (entries) =>
    Record.map(
        Array.groupBy(
            entries.flatMap((entry) =>
                Match.value(entry).pipe(
                    Match.discriminators('type')({ Counter: ({ state }) => [state.count], Gauge: ({ state }) => [state.value] }),
                    Match.orElse(() => []),
                    Array.map((value) => ({ id: entry.id, attributes: Record.remove(entry.attributes ?? {}, 'unit'), value })),
                ),
            ),
            Struct.get('id'),
        ),
        Array.map(Struct.omit(['id'])),
    ),
);
const majorCollection = Schema.is(Schema.Struct({ detail: Schema.Struct({ kind: Schema.Literal(constants.NODE_PERFORMANCE_GC_MAJOR) }) }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'reports an empty delay histogram and event loop utilization at the start of each scope',
    Effect.fnUntraced(function* () {
        const initial = yield* Layer.build(Series.layer(Schedule.recurs(0), RuntimeMetrics.eventLoop())).pipe(Effect.andThen(collected), Effect.scoped, Effect.provideService(Metric.MetricRegistry, new Map()));
        const delayNames = ['min', 'max', 'mean', 'stddev', 'p50', 'p90', 'p99'] as const;
        assert.deepStrictEqual(
            delayNames.map((stat) => initial[`nodejs.eventloop.delay.${stat}`]?.[0]?.value),
            [0, 0, 0, 0, 0, 0, 0],
        );
        const utilization = initial['nodejs.eventloop.utilization']?.[0]?.value;
        assert.isTrue(Predicate.isNumber(utilization) && Number.Number.isFinite(utilization) && utilization >= 0 && utilization <= 1);
        const active = initial['nodejs.eventloop.time']?.find(({ attributes }) => attributes['nodejs.eventloop.state'] === 'active')?.value;
        assert.isTrue(Predicate.isNumber(active) && active >= 0);
    }),
);

it.effect(
    'reports V8 heap spaces, GC duration, and bounded active resources without overwriting or prematurely deleting _OTHER',
    Effect.fnUntraced(
        function* () {
            const activeResources = vi.spyOn(process, 'getActiveResourcesInfo').mockReturnValueOnce(['Timeout', 'TCPWrap', 'Timeout', 'PipeWrap', 'TTYWrap', '_OTHER']).mockReturnValueOnce(['Timeout', 'TTYWrap']).mockReturnValueOnce(['Timeout']);
            yield* Layer.build(Series.layer(Schedule.spaced('1 second'), RuntimeMetrics.heap, RuntimeMetrics.resources(2)));
            const first = yield* collected;
            assert.deepStrictEqual(
                ['v8js.memory.heap.space.size', 'v8js.memory.heap.used', 'v8js.memory.heap.space.available_size', 'v8js.memory.heap.space.physical_size'].map((id) => first[id]?.length),
                Array.replicate(getHeapSpaceStatistics().length, 4),
            );
            assert.sameDeepMembers(first['v8js.resource.active'] ?? [], [
                { attributes: { 'v8js.resource.type': 'Timeout' }, value: 2n },
                { attributes: { 'v8js.resource.type': 'TCPWrap' }, value: 1n },
                { attributes: { 'v8js.resource.type': '_OTHER' }, value: 3n },
            ]);
            yield* TestClock.adjust('1 second');
            assert.sameDeepMembers((yield* collected)['v8js.resource.active'] ?? [], [
                { attributes: { 'v8js.resource.type': 'Timeout' }, value: 1n },
                { attributes: { 'v8js.resource.type': '_OTHER' }, value: 1n },
            ]);
            yield* TestClock.adjust('1 second');
            assert.sameDeepMembers((yield* collected)['v8js.resource.active'] ?? [], [{ attributes: { 'v8js.resource.type': 'Timeout' }, value: 1n }]);
            assert.strictEqual(activeResources.mock.calls.length, 3);
            const duration = Operation.duration(METRIC_V8JS_GC_DURATION, Metric.linearBoundaries({ start: 0, width: 0.01, count: 10 }));
            yield* Layer.build(RuntimeMetrics.garbageCollection(duration));
            yield* Effect.callback<void>((resume) => {
                const observer = new PerformanceObserver((batch) =>
                    batch
                        .getEntries()
                        .filter(majorCollection)
                        .forEach(() => resume(Effect.void)),
                );
                observer.observe({ entryTypes: ['gc'] });
                queryObjects(PerformanceObserver);
                return Effect.sync(() => observer.disconnect());
            });
            const gc = (yield* Metric.snapshot).find(({ id, attributes }) => id === METRIC_V8JS_GC_DURATION && attributes?.['v8js.gc.type'] === 'major');
            assert.isTrue(gc?.type === 'Histogram' && gc.state.count > 0 && gc.state.sum > 0 && gc.attributes?.['unit'] === 's');
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
