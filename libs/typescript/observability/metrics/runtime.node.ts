import { constants, eventLoopUtilization, type EventLoopMonitorOptions, monitorEventLoopDelay, type PerformanceEntry, PerformanceObserver } from 'node:perf_hooks';
import process from 'node:process';
import { getHeapSpaceStatistics } from 'node:v8';
import { ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import {
    ATTR_NODEJS_EVENTLOOP_STATE,
    ATTR_V8JS_GC_TYPE,
    ATTR_V8JS_HEAP_SPACE_NAME,
    ATTR_V8JS_RESOURCE_TYPE,
    METRIC_NODEJS_EVENTLOOP_DELAY_MAX,
    METRIC_NODEJS_EVENTLOOP_DELAY_MEAN,
    METRIC_NODEJS_EVENTLOOP_DELAY_MIN,
    METRIC_NODEJS_EVENTLOOP_DELAY_P50,
    METRIC_NODEJS_EVENTLOOP_DELAY_P90,
    METRIC_NODEJS_EVENTLOOP_DELAY_P99,
    METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV,
    METRIC_NODEJS_EVENTLOOP_TIME,
    METRIC_NODEJS_EVENTLOOP_UTILIZATION,
    METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE,
    METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE,
    METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE,
    METRIC_V8JS_MEMORY_HEAP_USED,
    METRIC_V8JS_RESOURCE_ACTIVE,
    NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE,
    NODEJS_EVENTLOOP_STATE_VALUE_IDLE,
    V8JS_GC_TYPE_VALUE_INCREMENTAL,
    V8JS_GC_TYPE_VALUE_MAJOR,
    V8JS_GC_TYPE_VALUE_MINOR,
    V8JS_GC_TYPE_VALUE_WEAKCB,
} from '@opentelemetry/semantic-conventions/incubating';
import { Duration, Effect, Layer, Metric, MutableRef, Record, Schema } from 'effect';
import { Series } from '#/series';

// --- [VALUES] --------------------------------------------------------------------------

const gcTypes = new Map([
    [constants.NODE_PERFORMANCE_GC_MAJOR, V8JS_GC_TYPE_VALUE_MAJOR],
    [constants.NODE_PERFORMANCE_GC_MINOR, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_INCREMENTAL, V8JS_GC_TYPE_VALUE_INCREMENTAL],
    [constants.NODE_PERFORMANCE_GC_WEAKCB, V8JS_GC_TYPE_VALUE_WEAKCB],
]);

const spaces = { [METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE]: 'space_size', [METRIC_V8JS_MEMORY_HEAP_USED]: 'space_used_size', [METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE]: 'space_available_size', [METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE]: 'physical_space_size' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const gcEntry = Schema.is(Schema.Struct({ detail: Schema.Struct({ kind: Schema.Int }) }));

const RuntimeMetrics = {
    heap: Series.observe(
        () => new Map(getHeapSpaceStatistics().map((space) => [space.space_name, space])),
        (name, register) => Record.collect(spaces, (id, field) => register(Metric.gauge(id, { attributes: { [ATTR_V8JS_HEAP_SPACE_NAME]: name, unit: 'By' } }), (space) => ({ value: space[field] }))),
    ),
    resources: (maximum: number) =>
        Effect.suspend(() => {
            const classify = Series.limit(maximum);
            return Series.observe(
                () => Map.groupBy(process.getActiveResourcesInfo(), classify),
                (type, register) => [register(Metric.gauge(METRIC_V8JS_RESOURCE_ACTIVE, { bigint: true, attributes: { [ATTR_V8JS_RESOURCE_TYPE]: type, unit: '{resource}' } }), (group) => ({ value: BigInt(group.length) }))],
            );
        }),
    eventLoop: Effect.fnUntraced(function* (options?: EventLoopMonitorOptions) {
        const delay = yield* Effect.acquireDisposable(Effect.sync(() => monitorEventLoopDelay(options)));
        delay.enable();
        const initial = eventLoopUtilization();
        const previous = MutableRef.make(initial);
        const durations = {
            [METRIC_NODEJS_EVENTLOOP_DELAY_MIN]: () => delay.min,
            [METRIC_NODEJS_EVENTLOOP_DELAY_MAX]: () => delay.max,
            [METRIC_NODEJS_EVENTLOOP_DELAY_MEAN]: () => delay.mean,
            [METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV]: () => delay.stddev,
            [METRIC_NODEJS_EVENTLOOP_DELAY_P50]: () => delay.percentile(50),
            [METRIC_NODEJS_EVENTLOOP_DELAY_P90]: () => delay.percentile(90),
            [METRIC_NODEJS_EVENTLOOP_DELAY_P99]: () => delay.percentile(99),
        };
        return yield* Series.observe(
            () => {
                const current = eventLoopUtilization();
                const elapsed = eventLoopUtilization(current, initial);
                const window = eventLoopUtilization(current, MutableRef.getAndSet(previous, current));
                const observations = {
                    ...Record.map(durations, (read) => (delay.count === 0 ? 0 : Duration.toSeconds({ nanoseconds: read() }))),
                    [METRIC_NODEJS_EVENTLOOP_UTILIZATION]: window.utilization || 0,
                    [NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE]: Duration.toSeconds(elapsed.active),
                    [NODEJS_EVENTLOOP_STATE_VALUE_IDLE]: Duration.toSeconds(elapsed.idle),
                };
                delay.reset();
                return new Map(Record.toEntries(observations));
            },
            (key, register) => [
                key === NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE || key === NODEJS_EVENTLOOP_STATE_VALUE_IDLE
                    ? register(Metric.counter(METRIC_NODEJS_EVENTLOOP_TIME, { incremental: true, attributes: { [ATTR_NODEJS_EVENTLOOP_STATE]: key, unit: 's' } }), (count) => ({ count, incremental: true }))
                    : register(Metric.gauge(key, { attributes: { unit: key === METRIC_NODEJS_EVENTLOOP_UTILIZATION ? '1' : 's' } }), (value) => ({ value })),
            ],
        );
    }),
    garbageCollection: (duration: Metric.Metric<Duration.Duration, unknown>) =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const context = yield* Effect.context<never>();
                const record = (entry: PerformanceEntry) => {
                    const kind = gcEntry(entry) ? gcTypes.get(entry.detail.kind) : undefined;
                    Metric.withAttributes(duration, { [ATTR_V8JS_GC_TYPE]: kind ?? ERROR_TYPE_VALUE_OTHER }).updateUnsafe(Duration.millis(entry.duration), context);
                };
                const observer = yield* Effect.acquireRelease(
                    Effect.sync(() => new PerformanceObserver((entries) => entries.getEntries().forEach(record))),
                    (subscription) =>
                        Effect.sync(() => {
                            subscription.takeRecords().forEach(record);
                            subscription.disconnect();
                        }),
                );
                observer.observe({ entryTypes: ['gc'] });
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RuntimeMetrics };
