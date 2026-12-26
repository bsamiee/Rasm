import { cpus, totalmem, uptime } from 'node:os';
import { constants, eventLoopUtilization, type EventLoopMonitorOptions, monitorEventLoopDelay, type PerformanceEntry, PerformanceObserver } from 'node:perf_hooks';
import process from 'node:process';
import { getHeapSpaceStatistics } from 'node:v8';
import { ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
import {
    ATTR_CPU_LOGICAL_NUMBER,
    ATTR_CPU_MODE,
    ATTR_DISK_IO_DIRECTION,
    ATTR_NETWORK_INTERFACE_NAME,
    ATTR_NETWORK_IO_DIRECTION,
    ATTR_NODEJS_EVENTLOOP_STATE,
    ATTR_PROCESS_CONTEXT_SWITCH_TYPE,
    ATTR_SYSTEM_MEMORY_STATE,
    ATTR_SYSTEM_PAGING_DIRECTION,
    ATTR_SYSTEM_PAGING_FAULT_TYPE,
    ATTR_V8JS_GC_TYPE,
    ATTR_V8JS_HEAP_SPACE_NAME,
    ATTR_V8JS_RESOURCE_TYPE,
    CPU_MODE_VALUE_IDLE,
    CPU_MODE_VALUE_INTERRUPT,
    CPU_MODE_VALUE_NICE,
    CPU_MODE_VALUE_SYSTEM,
    CPU_MODE_VALUE_USER,
    DISK_IO_DIRECTION_VALUE_READ,
    DISK_IO_DIRECTION_VALUE_WRITE,
    METRIC_NODEJS_EVENTLOOP_DELAY_MAX,
    METRIC_NODEJS_EVENTLOOP_DELAY_MEAN,
    METRIC_NODEJS_EVENTLOOP_DELAY_MIN,
    METRIC_NODEJS_EVENTLOOP_DELAY_P50,
    METRIC_NODEJS_EVENTLOOP_DELAY_P90,
    METRIC_NODEJS_EVENTLOOP_DELAY_P99,
    METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV,
    METRIC_NODEJS_EVENTLOOP_TIME,
    METRIC_NODEJS_EVENTLOOP_UTILIZATION,
    METRIC_PROCESS_CONTEXT_SWITCHES,
    METRIC_PROCESS_CPU_TIME,
    METRIC_PROCESS_DISK_IO,
    METRIC_PROCESS_DISK_OPERATIONS,
    METRIC_PROCESS_MEMORY_USAGE,
    METRIC_PROCESS_MEMORY_VIRTUAL,
    METRIC_PROCESS_PAGING_FAULTS,
    METRIC_PROCESS_THREAD_COUNT,
    METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT,
    METRIC_PROCESS_UPTIME,
    METRIC_SYSTEM_CPU_TIME,
    METRIC_SYSTEM_MEMORY_LIMIT,
    METRIC_SYSTEM_MEMORY_USAGE,
    METRIC_SYSTEM_NETWORK_ERRORS,
    METRIC_SYSTEM_NETWORK_IO,
    METRIC_SYSTEM_NETWORK_PACKET_COUNT,
    METRIC_SYSTEM_NETWORK_PACKET_DROPPED,
    METRIC_SYSTEM_PAGING_FAULTS,
    METRIC_SYSTEM_PAGING_OPERATIONS,
    METRIC_SYSTEM_UPTIME,
    METRIC_V8JS_GC_DURATION,
    METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE,
    METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE,
    METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE,
    METRIC_V8JS_MEMORY_HEAP_USED,
    METRIC_V8JS_RESOURCE_ACTIVE,
    NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE,
    NODEJS_EVENTLOOP_STATE_VALUE_IDLE,
    PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY,
    PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY,
    SYSTEM_MEMORY_STATE_VALUE_AVAILABLE,
    SYSTEM_MEMORY_STATE_VALUE_USED,
    SYSTEM_PAGING_DIRECTION_VALUE_IN,
    SYSTEM_PAGING_DIRECTION_VALUE_OUT,
    SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR,
    SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR,
    V8JS_GC_TYPE_VALUE_INCREMENTAL,
    V8JS_GC_TYPE_VALUE_MAJOR,
    V8JS_GC_TYPE_VALUE_MINOR,
    V8JS_GC_TYPE_VALUE_WEAKCB,
} from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Cause, Duration, Effect, Function, Layer, Match, Metric, MutableRef, type PlatformError, Record, Schema, Struct, UndefinedOr } from 'effect';
import { observableMetrics } from '#/metrics/observable';
import { OperationMetrics } from '#/metrics/operation';
import { SystemStatistics } from '#/metrics/system-statistics.node';

// --- [VALUES] --------------------------------------------------------------------------

const DELAYS = { [METRIC_NODEJS_EVENTLOOP_DELAY_P50]: 50, [METRIC_NODEJS_EVENTLOOP_DELAY_P90]: 90, [METRIC_NODEJS_EVENTLOOP_DELAY_P99]: 99 };
const SPACES = { [METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE]: 'space_size', [METRIC_V8JS_MEMORY_HEAP_USED]: 'space_used_size', [METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE]: 'space_available_size', [METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE]: 'physical_space_size' } as const;
const CPU_MODES = { user: CPU_MODE_VALUE_USER, nice: CPU_MODE_VALUE_NICE, sys: CPU_MODE_VALUE_SYSTEM, idle: CPU_MODE_VALUE_IDLE, irq: CPU_MODE_VALUE_INTERRUPT } as const;

const INSTRUMENTS = {
    ...Struct.Record([METRIC_PROCESS_UPTIME, METRIC_SYSTEM_UPTIME, METRIC_NODEJS_EVENTLOOP_DELAY_MIN, METRIC_NODEJS_EVENTLOOP_DELAY_MAX, METRIC_NODEJS_EVENTLOOP_DELAY_MEAN, METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV, ...Struct.keys(DELAYS)], { kind: 'gauge', unit: 's' } as const),
    ...Struct.Record([METRIC_PROCESS_CPU_TIME, METRIC_SYSTEM_CPU_TIME, METRIC_NODEJS_EVENTLOOP_TIME], { kind: 'counter', unit: 's' } as const),
    ...Struct.Record([METRIC_PROCESS_MEMORY_USAGE, METRIC_PROCESS_MEMORY_VIRTUAL, METRIC_SYSTEM_MEMORY_LIMIT, METRIC_SYSTEM_MEMORY_USAGE, ...Struct.keys(SPACES)], { kind: 'upDownCounter', unit: 'By' } as const),
    ...Struct.Record([METRIC_PROCESS_DISK_IO, METRIC_SYSTEM_NETWORK_IO], { kind: 'counter', unit: 'By' } as const),
    ...Struct.Record([METRIC_PROCESS_PAGING_FAULTS, METRIC_SYSTEM_PAGING_FAULTS], { kind: 'counter', unit: '{fault}' } as const),
    ...Struct.Record([METRIC_PROCESS_DISK_OPERATIONS, METRIC_SYSTEM_PAGING_OPERATIONS], { kind: 'counter', unit: '{operation}' } as const),
    ...Struct.Record([METRIC_SYSTEM_NETWORK_PACKET_COUNT, METRIC_SYSTEM_NETWORK_PACKET_DROPPED], { kind: 'counter', unit: '{packet}' } as const),
    [METRIC_SYSTEM_NETWORK_ERRORS]: { kind: 'counter', unit: '{error}' },
    [METRIC_PROCESS_CONTEXT_SWITCHES]: { kind: 'counter', unit: '{context_switch}' },
    [METRIC_PROCESS_THREAD_COUNT]: { kind: 'upDownCounter', unit: '{thread}' },
    [METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT]: { kind: 'upDownCounter', unit: '{file_descriptor}' },
    [METRIC_V8JS_RESOURCE_ACTIVE]: { kind: 'upDownCounter', unit: '{resource}' },
    [METRIC_NODEJS_EVENTLOOP_UTILIZATION]: { kind: 'gauge', unit: '1' },
} as const;

const GC_TYPES = new Map([
    [constants.NODE_PERFORMANCE_GC_MAJOR, V8JS_GC_TYPE_VALUE_MAJOR],
    [constants.NODE_PERFORMANCE_GC_MINOR, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_MINOR_MARK_SWEEP, V8JS_GC_TYPE_VALUE_MINOR],
    [constants.NODE_PERFORMANCE_GC_INCREMENTAL, V8JS_GC_TYPE_VALUE_INCREMENTAL],
    [constants.NODE_PERFORMANCE_GC_WEAKCB, V8JS_GC_TYPE_VALUE_WEAKCB],
]);

// --- [TYPES] ---------------------------------------------------------------------------

type Readings = readonly (readonly [metric: keyof typeof INSTRUMENTS, value: number | undefined, attributes?: Metric.Metric.AttributeSet])[];

// --- [OPERATIONS] ----------------------------------------------------------------------

const size = UndefinedOr.map(ByteSize.toNumberUnsafe);

const withFallback = <A>(read: Effect.Effect<A, PlatformError.PlatformError>, fallback: A) => Effect.catch(read, (error) => Effect.as(Effect.logWarning('system statistics unavailable', Cause.fail(error)), fallback));

const readBasicProcess = Effect.sync((): Readings => {
    const { user, system } = process.cpuUsage();
    return [
        [METRIC_PROCESS_CPU_TIME, user / 1e6, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_USER }],
        [METRIC_PROCESS_CPU_TIME, system / 1e6, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_SYSTEM }],
        [METRIC_PROCESS_MEMORY_USAGE, process.memoryUsage.rss()],
    ];
});

const readProcess = Effect.fnUntraced(function* ({ process: statistics }: SystemStatistics['Service']) {
    const { threads, virtual, descriptors, disk } = yield* withFallback(statistics, {});
    const usage = process.resourceUsage();
    return [
        [METRIC_PROCESS_UPTIME, process.uptime()],
        [METRIC_PROCESS_CPU_TIME, usage.userCPUTime / 1e6, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_USER }],
        [METRIC_PROCESS_CPU_TIME, usage.systemCPUTime / 1e6, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_SYSTEM }],
        [METRIC_PROCESS_MEMORY_USAGE, process.memoryUsage.rss()],
        [METRIC_PROCESS_MEMORY_VIRTUAL, size(virtual)],
        [METRIC_PROCESS_THREAD_COUNT, threads],
        [METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, descriptors],
        [METRIC_PROCESS_PAGING_FAULTS, usage.minorPageFault, { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR }],
        [METRIC_PROCESS_PAGING_FAULTS, usage.majorPageFault, { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR }],
        [METRIC_PROCESS_CONTEXT_SWITCHES, usage.voluntaryContextSwitches, { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY }],
        [METRIC_PROCESS_CONTEXT_SWITCHES, usage.involuntaryContextSwitches, { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY }],
        [METRIC_PROCESS_DISK_IO, size(disk?.[DISK_IO_DIRECTION_VALUE_READ]), { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_READ }],
        [METRIC_PROCESS_DISK_IO, size(disk?.[DISK_IO_DIRECTION_VALUE_WRITE]), { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_WRITE }],
        [METRIC_PROCESS_DISK_OPERATIONS, usage.fsRead, { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_READ }],
        [METRIC_PROCESS_DISK_OPERATIONS, usage.fsWrite, { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_WRITE }],
    ] satisfies Readings;
});

const readSystem = Effect.fnUntraced(function* ({ memory, interfaces }: SystemStatistics['Service']) {
    const { used, available, paging } = yield* withFallback(memory, {});
    const limit = totalmem();
    const free = size(available) ?? UndefinedOr.map(size(used), (usedBytes) => limit - usedBytes);
    const pagingAttributes = (direction: string, type: string) => ({ [ATTR_SYSTEM_PAGING_DIRECTION]: direction, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: type });
    return [
        [METRIC_SYSTEM_UPTIME, uptime()],
        ...cpus().flatMap(({ times }, index) => Record.collect(CPU_MODES, (field, mode) => [METRIC_SYSTEM_CPU_TIME, times[field] / 1000, { [ATTR_CPU_LOGICAL_NUMBER]: `${index}`, [ATTR_CPU_MODE]: mode }] as const)),
        [METRIC_SYSTEM_MEMORY_LIMIT, limit],
        [METRIC_SYSTEM_MEMORY_USAGE, free, { [ATTR_SYSTEM_MEMORY_STATE]: SYSTEM_MEMORY_STATE_VALUE_AVAILABLE }],
        [METRIC_SYSTEM_MEMORY_USAGE, UndefinedOr.map(free, (freeBytes) => limit - freeBytes), { [ATTR_SYSTEM_MEMORY_STATE]: SYSTEM_MEMORY_STATE_VALUE_USED }],
        [METRIC_SYSTEM_PAGING_FAULTS, UndefinedOr.map(paging, ({ faults, majorFaults = 0 }) => faults - majorFaults), paging?.majorFaults === undefined ? {} : { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR }],
        [METRIC_SYSTEM_PAGING_FAULTS, paging?.majorFaults, { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR }],
        [METRIC_SYSTEM_PAGING_OPERATIONS, paging?.pageins, pagingAttributes(SYSTEM_PAGING_DIRECTION_VALUE_IN, SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR)],
        [METRIC_SYSTEM_PAGING_OPERATIONS, paging?.pageouts, pagingAttributes(SYSTEM_PAGING_DIRECTION_VALUE_OUT, SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR)],
        [METRIC_SYSTEM_PAGING_OPERATIONS, paging?.swapins, pagingAttributes(SYSTEM_PAGING_DIRECTION_VALUE_IN, SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR)],
        [METRIC_SYSTEM_PAGING_OPERATIONS, paging?.swapouts, pagingAttributes(SYSTEM_PAGING_DIRECTION_VALUE_OUT, SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR)],
        ...(yield* withFallback(interfaces, [])).flatMap(({ name, traffic }) =>
            Record.toEntries(traffic).flatMap(([direction, transfer]): Readings => {
                const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: name, [ATTR_NETWORK_IO_DIRECTION]: direction };
                return [
                    [METRIC_SYSTEM_NETWORK_IO, size(transfer.bytes), attributes],
                    [METRIC_SYSTEM_NETWORK_PACKET_COUNT, transfer.packets, attributes],
                    [METRIC_SYSTEM_NETWORK_ERRORS, transfer.errors, attributes],
                    [METRIC_SYSTEM_NETWORK_PACKET_DROPPED, transfer.drops, attributes],
                ];
            }),
        ),
    ] satisfies Readings;
});

const readHeap = Effect.sync((): Readings => getHeapSpaceStatistics().flatMap((space) => Record.collect(SPACES, (metric, field) => [metric, space[field], { [ATTR_V8JS_HEAP_SPACE_NAME]: space.space_name }] as const)));

const watchResources = Effect.sync(() => {
    const observedTypes = new Set<string>();
    return (): Readings => {
        const active = Array.groupBy(process.getActiveResourcesInfo(), Function.identity);
        Record.keys(active).forEach((type) => {
            observedTypes.add(type);
        });
        return Array.fromIterable(observedTypes).map((type) => [METRIC_V8JS_RESOURCE_ACTIVE, active[type]?.length ?? 0, { [ATTR_V8JS_RESOURCE_TYPE]: type }]);
    };
});

const watchEventLoop = Effect.fnUntraced(function* (options: EventLoopMonitorOptions) {
    const delay = yield* Effect.acquireDisposable(Effect.sync(() => monitorEventLoopDelay(options)));
    delay.enable();
    const previous = MutableRef.make(eventLoopUtilization());
    return (): Readings => {
        const current = eventLoopUtilization();
        const { utilization } = eventLoopUtilization(current, MutableRef.getAndSet(previous, current));
        const seconds = (nanoseconds: number) => (delay.count === 0 ? 0 : nanoseconds / 1e9);
        const readings: Readings = [
            [METRIC_NODEJS_EVENTLOOP_DELAY_MIN, seconds(delay.min)],
            [METRIC_NODEJS_EVENTLOOP_DELAY_MAX, seconds(delay.max)],
            [METRIC_NODEJS_EVENTLOOP_DELAY_MEAN, seconds(delay.mean)],
            [METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV, seconds(delay.stddev)],
            ...Record.collect(DELAYS, (metric, percentile) => [metric, seconds(delay.percentile(percentile))] as const),
            [METRIC_NODEJS_EVENTLOOP_UTILIZATION, utilization || 0],
            [METRIC_NODEJS_EVENTLOOP_TIME, current.active / 1000, { [ATTR_NODEJS_EVENTLOOP_STATE]: NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE }],
            [METRIC_NODEJS_EVENTLOOP_TIME, current.idle / 1000, { [ATTR_NODEJS_EVENTLOOP_STATE]: NODEJS_EVENTLOOP_STATE_VALUE_IDLE }],
        ];
        delay.reset();
        return readings;
    };
});

const isCollection = Schema.is(Schema.Struct({ detail: Schema.Struct({ kind: Schema.Int }) }));

const recordCollections = Effect.fnUntraced(function* (boundaries: OperationMetrics['boundaries']) {
    const context = yield* Effect.context<never>();
    const { duration } = new OperationMetrics({ name: METRIC_V8JS_GC_DURATION, boundaries });
    const record = (entry: PerformanceEntry) => {
        Metric.withAttributes(duration, { [ATTR_V8JS_GC_TYPE]: (isCollection(entry) ? GC_TYPES.get(entry.detail.kind) : undefined) ?? ERROR_TYPE_VALUE_OTHER }).updateUnsafe(Duration.millis(entry.duration), context);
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
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtimeMetrics = (
    options: {
        readonly fibers?: boolean | undefined;
        readonly process?: false | 'basic' | 'detailed' | undefined;
        readonly heap?: boolean | undefined;
        readonly resources?: boolean | undefined;
        readonly eventLoop?: false | EventLoopMonitorOptions | undefined;
        readonly garbageCollection?: false | true | OperationMetrics['boundaries'];
        readonly system?: boolean | undefined;
    } = {},
) => {
    const { fibers = false, process: processMode = 'basic', heap = false, resources = false, eventLoop = false, garbageCollection = false, system = false } = options;
    return Effect.gen(function* () {
        const statistics = yield* SystemStatistics;
        yield* garbageCollection === false ? Effect.void : recordCollections(garbageCollection === true ? { min: '1 milli', max: '10 seconds' } : garbageCollection);
        const samplers = yield* Effect.all([...(resources ? [watchResources] : []), ...(eventLoop === false ? [] : [watchEventLoop(eventLoop)])]);
        const processReads: readonly Effect.Effect<Readings>[] = Match.value(processMode).pipe(
            Match.when(false, Array.empty<Effect.Effect<Readings>>),
            Match.when('basic', () => [readBasicProcess]),
            Match.when('detailed', () => [readProcess(statistics)]),
            Match.exhaustive,
        );
        const reads = [...processReads, ...(heap ? [readHeap] : []), ...(system ? [readSystem(statistics)] : []), ...samplers.map(Effect.sync<Readings>)];
        const read = Effect.map(Effect.all(reads), Array.flatten);
        return Layer.merge(observableMetrics(INSTRUMENTS, read), fibers ? Metric.enableRuntimeMetricsLayer : Layer.empty);
    }).pipe(Layer.unwrap);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runtimeMetrics };
