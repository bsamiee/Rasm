import { constants, eventLoopUtilization, monitorEventLoopDelay, PerformanceObserver } from 'node:perf_hooks';
import process from 'node:process';
import { getHeapSpaceStatistics, type HeapSpaceInfo } from 'node:v8';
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
    V8JS_HEAP_SPACE_NAME_VALUE_CODE_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_CODE_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_MAP_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_NEW_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_NEW_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_OLD_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_READ_ONLY_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_TRUSTED_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_TRUSTED_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_TRUSTED_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_TRUSTED_SPACE,
} from '@opentelemetry/semantic-conventions/incubating';
import { Array, type Duration, Effect, Function, Layer, MutableRef, Number, Option, Schema, UndefinedOr } from 'effect';
import type { OtlpMetrics } from 'effect/observability';
import { Sampling } from '#/collectors/sampling';
import { Boundaries } from '#/measurement/boundaries';
import { Instrument } from '#/measurement/instrument';
import { Unit } from '#/measurement/unit';

// --- [TYPES] ---------------------------------------------------------------------------

interface V8CollectorOptions {
    readonly scopes?: readonly ('eventLoop' | 'v8')[] | undefined;
    readonly resolution?: number | undefined;
    readonly samplePerIteration?: boolean | undefined;
    readonly pollInterval?: Duration.Input | undefined;
    readonly maxResourceTypes?: number | undefined;
    readonly temporality?: OtlpMetrics.AggregationTemporality | undefined;
    readonly baselineDelta?: boolean | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SCOPES = ['eventLoop', 'v8'] as const;
const DEFAULT_MAX_RESOURCE_TYPES = 128;
const ZERO_DELAY = { min: 0, max: 0, mean: 0, stddev: 0, p50: 0, p90: 0, p99: 0 } as const;
const GC_TYPE_VALUES = [V8JS_GC_TYPE_VALUE_MAJOR, V8JS_GC_TYPE_VALUE_MINOR, V8JS_GC_TYPE_VALUE_INCREMENTAL, V8JS_GC_TYPE_VALUE_WEAKCB] as const;
const HEAP_SPACES = [
    V8JS_HEAP_SPACE_NAME_VALUE_CODE_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_CODE_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_MAP_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_NEW_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_NEW_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_OLD_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_READ_ONLY_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_TRUSTED_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_SHARED_TRUSTED_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_TRUSTED_LARGE_OBJECT_SPACE,
    V8JS_HEAP_SPACE_NAME_VALUE_TRUSTED_SPACE,
] as const;
const GC_KIND_MAP: ReadonlyMap<number, (typeof GC_TYPE_VALUES)[number]> = new Map([
    [constants.NODE_PERFORMANCE_GC_MAJOR, V8JS_GC_TYPE_VALUE_MAJOR],
    [constants.NODE_PERFORMANCE_GC_MINOR, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_INCREMENTAL, V8JS_GC_TYPE_VALUE_INCREMENTAL],
    [constants.NODE_PERFORMANCE_GC_WEAKCB, V8JS_GC_TYPE_VALUE_WEAKCB],
]);

// --- [MODELS] --------------------------------------------------------------------------

const HeapSpaceAttributes = Schema.Struct({ [ATTR_V8JS_HEAP_SPACE_NAME]: Schema.Literals(HEAP_SPACES) });
const decodeGcEntry = Schema.decodeUnknownOption(Schema.Struct({ duration: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), detail: Schema.Struct({ kind: Schema.Int, flags: Schema.Int }) }));

const makeResourceActive = (max: number) => Instrument.gauge({ name: METRIC_V8JS_RESOURCE_ACTIVE, description: 'Number of active Node.js resources by type', unit: Unit.count('resource'), bigint: true, attributes: Schema.Struct({ [ATTR_V8JS_RESOURCE_TYPE]: Instrument.capped(Schema.NonEmptyString, { max }) }) });

const instruments = {
    delayMin: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_MIN, description: 'Event loop minimum delay', unit: 's' }),
    delayMax: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_MAX, description: 'Event loop maximum delay', unit: 's' }),
    delayMean: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_MEAN, description: 'Event loop mean delay', unit: 's' }),
    delayStddev: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV, description: 'Event loop delay standard deviation', unit: 's' }),
    delayP50: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_P50, description: 'Event loop 50th percentile delay', unit: 's' }),
    delayP90: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_P90, description: 'Event loop 90th percentile delay', unit: 's' }),
    delayP99: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_DELAY_P99, description: 'Event loop 99th percentile delay', unit: 's' }),
    eventLoopTime: Instrument.counter({
        name: METRIC_NODEJS_EVENTLOOP_TIME,
        description: 'Cumulative duration of time the event loop has been in each state',
        unit: 's',
        attributes: Schema.Struct({ [ATTR_NODEJS_EVENTLOOP_STATE]: Schema.Literals([NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE, NODEJS_EVENTLOOP_STATE_VALUE_IDLE]) }),
    }),
    eventLoopUtilization: Instrument.gauge({ name: METRIC_NODEJS_EVENTLOOP_UTILIZATION, description: 'Event loop utilization', unit: '1' }),
    gcDuration: Instrument.histogram({ name: METRIC_V8JS_GC_DURATION, description: 'Garbage collection duration', unit: 's', boundaries: Boundaries.exponential({ min: 0.001, max: 10, precision: 0.35 }), attributes: Schema.Struct({ [ATTR_V8JS_GC_TYPE]: Schema.Literals(GC_TYPE_VALUES) }) }),
    heapSpaceSize: Instrument.upDownCounter({ name: METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE, description: 'Total heap memory size pre-allocated for a heap space', unit: 'By', bigint: true, attributes: HeapSpaceAttributes }),
    heapUsed: Instrument.upDownCounter({ name: METRIC_V8JS_MEMORY_HEAP_USED, description: 'Heap memory size allocated', unit: 'By', bigint: true, attributes: HeapSpaceAttributes }),
    heapSpaceAvailableSize: Instrument.upDownCounter({ name: METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE, description: 'Heap space available size', unit: 'By', bigint: true, attributes: HeapSpaceAttributes }),
    heapSpacePhysicalSize: Instrument.upDownCounter({ name: METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE, description: 'Committed size of a heap space', unit: 'By', bigint: true, attributes: HeapSpaceAttributes }),
    resourceActive: makeResourceActive(DEFAULT_MAX_RESOURCE_TYPES),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const nsToSeconds = (value: number): number => (Number.Number.isFinite(value) ? Unit.convert(value, 'ns', 's') : 0);

const attachEventLoop = Effect.fnUntraced(function* (options: V8CollectorOptions | undefined, useBaseline: boolean) {
    const histogram = yield* Effect.acquireDisposable(
        Effect.sync(() => {
            const monitor = monitorEventLoopDelay({ ...(options?.resolution !== undefined && { resolution: options.resolution }), ...(options?.samplePerIteration !== undefined && { samplePerIteration: options.samplePerIteration }) });
            monitor.enable();
            return monitor;
        }),
    );
    yield* Sampling.batch({
        sample: () => {
            const hasSamples = histogram.count > 0;
            const snapshot = hasSamples
                ? { min: nsToSeconds(histogram.min), max: nsToSeconds(histogram.max), mean: nsToSeconds(histogram.mean), stddev: nsToSeconds(histogram.stddev), p50: nsToSeconds(histogram.percentile(50)), p90: nsToSeconds(histogram.percentile(90)), p99: nsToSeconds(histogram.percentile(99)) }
                : ZERO_DELAY;
            return hasSamples ? Function.SK(histogram.reset(), snapshot) : snapshot;
        },
        metrics: [
            Sampling.bind(instruments.delayMin, ({ min }) => min),
            Sampling.bind(instruments.delayMax, ({ max }) => max),
            Sampling.bind(instruments.delayMean, ({ mean }) => mean),
            Sampling.bind(instruments.delayStddev, ({ stddev }) => stddev),
            Sampling.bind(instruments.delayP50, ({ p50 }) => p50),
            Sampling.bind(instruments.delayP90, ({ p90 }) => p90),
            Sampling.bind(instruments.delayP99, ({ p99 }) => p99),
        ],
    });
    const initialElu = eventLoopUtilization();
    const previousElu = MutableRef.make(initialElu);
    yield* Sampling.batch({
        sample: () => {
            const current = eventLoopUtilization();
            const prior = MutableRef.getAndSet(previousElu, current);
            const delta = eventLoopUtilization(current, prior);
            return { active: Unit.convert(Sampling.fromBaselineNumber(useBaseline, current.active, initialElu.active), 'ms', 's'), idle: Unit.convert(Sampling.fromBaselineNumber(useBaseline, current.idle, initialElu.idle), 'ms', 's'), utilization: Number.Number.isFinite(delta.utilization) ? delta.utilization : 0 };
        },
        metrics: [
            Sampling.bind(instruments.eventLoopTime, ({ active }) => active, { [ATTR_NODEJS_EVENTLOOP_STATE]: NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE }),
            Sampling.bind(instruments.eventLoopTime, ({ idle }) => idle, { [ATTR_NODEJS_EVENTLOOP_STATE]: NODEJS_EVENTLOOP_STATE_VALUE_IDLE }),
            Sampling.bind(instruments.eventLoopUtilization, ({ utilization }) => utilization),
        ],
    });
});

const attachV8 = Effect.fnUntraced(function* (options: V8CollectorOptions | undefined) {
    const context = yield* Effect.context<never>();
    const gcHandles = new Map(GC_TYPE_VALUES.map((type) => [type, instruments.gcDuration.curry({ [ATTR_V8JS_GC_TYPE]: type }).metric] as const));
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            const observer = new PerformanceObserver((list) => {
                list.getEntries().forEach((entry) => {
                    const parsed = Option.getOrUndefined(decodeGcEntry(entry));
                    const gcType = UndefinedOr.map(parsed, ({ detail }) => GC_KIND_MAP.get(detail.kind));
                    const metric = UndefinedOr.map(gcType, (type) => gcHandles.get(type));
                    metric?.updateUnsafe(Unit.convert(parsed?.duration ?? 0, 'ms', 's'), context);
                });
            });
            observer.observe({ entryTypes: ['gc'] });
            return observer;
        }),
        (observer) =>
            Effect.sync(() => {
                observer.disconnect();
            }),
    );
    yield* Sampling.batch({
        sample: () => new Map(getHeapSpaceStatistics().map((space) => [space.space_name, space] as const)),
        metrics: HEAP_SPACES.flatMap((space) => [
            Sampling.bind(instruments.heapSpaceSize, (spaces: ReadonlyMap<string, HeapSpaceInfo>) => BigInt(spaces.get(space)?.space_size ?? 0), { [ATTR_V8JS_HEAP_SPACE_NAME]: space }),
            Sampling.bind(instruments.heapUsed, (spaces: ReadonlyMap<string, HeapSpaceInfo>) => BigInt(spaces.get(space)?.space_used_size ?? 0), { [ATTR_V8JS_HEAP_SPACE_NAME]: space }),
            Sampling.bind(instruments.heapSpaceAvailableSize, (spaces: ReadonlyMap<string, HeapSpaceInfo>) => BigInt(spaces.get(space)?.space_available_size ?? 0), { [ATTR_V8JS_HEAP_SPACE_NAME]: space }),
            Sampling.bind(instruments.heapSpacePhysicalSize, (spaces: ReadonlyMap<string, HeapSpaceInfo>) => BigInt(spaces.get(space)?.physical_space_size ?? 0), { [ATTR_V8JS_HEAP_SPACE_NAME]: space }),
        ]),
    });
    const maxResourceTypes = options?.maxResourceTypes ?? DEFAULT_MAX_RESOURCE_TYPES;
    const resourceActive = maxResourceTypes === DEFAULT_MAX_RESOURCE_TYPES ? instruments.resourceActive : makeResourceActive(maxResourceTypes);
    const admitted = new Set<string>();
    yield* Sampling.poll({
        interval: options?.pollInterval ?? Sampling.DEFAULT_POLL_INTERVAL,
        sample: Effect.sync(() =>
            Array.reduce(process.getActiveResourcesInfo(), new Map<string, bigint>(), (totals, type) => {
                const key = (type === ERROR_TYPE_VALUE_OTHER || admitted.has(type) ? type : undefined) ?? (admitted.size < maxResourceTypes ? Function.SK(admitted.add(type), type) : ERROR_TYPE_VALUE_OTHER);
                totals.set(key, (totals.get(key) ?? 0n) + 1n);
                return totals;
            }),
        ),
        apply: (totals) => Effect.forEach(totals, ([type, count]) => resourceActive.set(count, { [ATTR_V8JS_RESOURCE_TYPE]: type }), { discard: true }).pipe(Effect.as(new Set(totals.keys()))),
        cleanup: (departed) => resourceActive.remove({ [ATTR_V8JS_RESOURCE_TYPE]: departed }),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const V8Collector = {
    instruments,
    layer: (options?: V8CollectorOptions): Layer.Layer<never> =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const scopes = options?.scopes ?? DEFAULT_SCOPES;
                const useBaseline = options?.baselineDelta ?? options?.temporality === 'delta';
                yield* Array.contains(scopes, 'eventLoop') ? attachEventLoop(options, useBaseline) : Effect.void;
                yield* Array.contains(scopes, 'v8') ? attachV8(options) : Effect.void;
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { V8Collector };
