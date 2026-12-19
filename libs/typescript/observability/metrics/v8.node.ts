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
    METRIC_V8JS_GC_DURATION,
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
import { Duration, Effect, Function, Layer, Metric, MutableRef, Predicate, Record, Schedule, Schema } from 'effect';
import { Operation } from '#/operation';

// --- [MODELS] --------------------------------------------------------------------------

const gcDetail = Schema.is(Schema.Struct({ kind: Schema.Int }));
const gcTypes = new Map([
    [constants.NODE_PERFORMANCE_GC_MAJOR, V8JS_GC_TYPE_VALUE_MAJOR],
    [constants.NODE_PERFORMANCE_GC_MINOR, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_INCREMENTAL, V8JS_GC_TYPE_VALUE_INCREMENTAL],
    [constants.NODE_PERFORMANCE_GC_WEAKCB, V8JS_GC_TYPE_VALUE_WEAKCB],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const observe = <A>(state: A) => ({ get: () => state, update: Function.constVoid, modify: Function.constVoid });
const sample = Effect.fnUntraced(function* (read: () => Metric.Registration[], schedule: Schedule.Schedule<unknown>) {
    const current = MutableRef.make<Metric.Registration[]>([]);
    const replace = (next: Metric.Registration[]) => MutableRef.getAndSet(current, next).forEach(({ remove }) => remove());
    yield* Effect.addFinalizer(() => Effect.sync(() => replace([])));
    yield* Effect.sync(() => replace(read())).pipe(Effect.repeat(schedule), Effect.forkScoped({ startImmediately: true }));
});

const eventLoop = (schedule: Schedule.Schedule<unknown>, options?: EventLoopMonitorOptions) =>
    Layer.effectDiscard(
        Effect.gen(function* () {
            const context = yield* Effect.context<never>();
            const delay = yield* Effect.acquireDisposable(Effect.sync(() => monitorEventLoopDelay(options)));
            delay.enable();
            const start = eventLoopUtilization();
            const previous = MutableRef.make(start);
            const states = [NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE, NODEJS_EVENTLOOP_STATE_VALUE_IDLE] as const;
            yield* sample(() => {
                const current = eventLoopUtilization();
                const window = eventLoopUtilization(current, MutableRef.getAndSet(previous, current));
                const elapsed = eventLoopUtilization(current, start);
                const timings = {
                    [METRIC_NODEJS_EVENTLOOP_DELAY_MIN]: delay.min,
                    [METRIC_NODEJS_EVENTLOOP_DELAY_MAX]: delay.max,
                    [METRIC_NODEJS_EVENTLOOP_DELAY_MEAN]: delay.mean,
                    [METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV]: delay.stddev,
                    [METRIC_NODEJS_EVENTLOOP_DELAY_P50]: delay.percentile(50),
                    [METRIC_NODEJS_EVENTLOOP_DELAY_P90]: delay.percentile(90),
                    [METRIC_NODEJS_EVENTLOOP_DELAY_P99]: delay.percentile(99),
                };
                const gauges = Record.collect(timings, (id, nanos) => {
                    const value = delay.count === 0 ? 0 : Duration.toSeconds(BigInt(Math.round(nanos)));
                    return Metric.registerUnsafe(Metric.gauge(id, { attributes: { unit: 's' } }), context, observe({ value }));
                });
                delay.reset();
                return [
                    ...gauges,
                    ...states.map((state) => Metric.registerUnsafe(Metric.counter(METRIC_NODEJS_EVENTLOOP_TIME, { incremental: true, attributes: { [ATTR_NODEJS_EVENTLOOP_STATE]: state, unit: 's' } }), context, observe({ count: Duration.toSeconds(elapsed[state]), incremental: true }))),
                    Metric.registerUnsafe(Metric.gauge(METRIC_NODEJS_EVENTLOOP_UTILIZATION, { attributes: { unit: '1' } }), context, observe({ value: window.utilization || 0 })),
                ];
            }, schedule);
        }),
    );

const heap = (schedule: Schedule.Schedule<unknown>, maxResourceTypes: number) =>
    Layer.effectDiscard(
        Effect.gen(function* () {
            const context = yield* Effect.context<never>();
            const resourceType = Operation.limit(maxResourceTypes);
            yield* sample(
                () => [
                    ...getHeapSpaceStatistics().flatMap((space) =>
                        Record.collect({ [METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE]: space.space_size, [METRIC_V8JS_MEMORY_HEAP_USED]: space.space_used_size, [METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE]: space.space_available_size, [METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE]: space.physical_space_size }, (id, value) =>
                            Metric.registerUnsafe(Metric.gauge(id, { attributes: { [ATTR_V8JS_HEAP_SPACE_NAME]: space.space_name, unit: 'By' } }), context, observe({ value })),
                        ),
                    ),
                    ...Map.groupBy(process.getActiveResourcesInfo(), resourceType)
                        .entries()
                        .map(([type, resources]) => Metric.registerUnsafe(Metric.gauge(METRIC_V8JS_RESOURCE_ACTIVE, { bigint: true, attributes: { [ATTR_V8JS_RESOURCE_TYPE]: type, unit: '{resource}' } }), context, observe({ value: BigInt(resources.length) }))),
                ],
                schedule,
            );
        }),
    );

const garbageCollection = (duration: Metric.Metric<Duration.Duration, unknown>) =>
    Layer.effectDiscard(
        Effect.gen(function* () {
            const context = yield* Effect.context<never>();
            const record = (entry: PerformanceEntry) => {
                const kind = Predicate.hasProperty(entry, 'detail') && gcDetail(entry.detail) ? gcTypes.get(entry.detail.kind) : undefined;
                Metric.withAttributes(duration, { [ATTR_V8JS_GC_TYPE]: kind ?? ERROR_TYPE_VALUE_OTHER }).updateUnsafe(Duration.millis(entry.duration), context);
            };
            const subscription = yield* Effect.acquireRelease(
                Effect.sync(() => new PerformanceObserver((entries) => entries.getEntries().forEach(record))),
                (observer) =>
                    Effect.sync(() => {
                        observer.takeRecords().forEach(record);
                        observer.disconnect();
                    }),
            );
            subscription.observe({ entryTypes: ['gc'] });
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const V8Collector = {
    eventLoop,
    heap,
    garbageCollection,
    layer: ({
        schedule = Schedule.spaced('10 seconds'),
        monitor,
        maxResourceTypes = 64,
        boundaries = Operation.relativeBoundaries({ min: 0.001, max: 10, precision: 0.35 }),
    }: { readonly schedule?: Schedule.Schedule<unknown>; readonly monitor?: EventLoopMonitorOptions; readonly maxResourceTypes?: number; readonly boundaries?: readonly number[] } = {}) =>
        Layer.mergeAll(eventLoop(schedule, monitor), heap(schedule, maxResourceTypes), garbageCollection(Operation.duration(METRIC_V8JS_GC_DURATION, boundaries))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { V8Collector };
