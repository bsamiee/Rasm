import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { availableParallelism, type CpuInfo, cpus, freemem, totalmem } from 'node:os';
import { type EventLoopUtilization, type Histogram, monitorEventLoopDelay, PerformanceObserver, constants as performanceConstants, performance } from 'node:perf_hooks';
import process from 'node:process';
import { getHeapSpaceStatistics, type HeapSpaceInfo } from 'node:v8';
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
    METRIC_PROCESS_CPU_UTILIZATION,
    METRIC_PROCESS_DISK_IO,
    METRIC_PROCESS_MEMORY_USAGE,
    METRIC_PROCESS_MEMORY_VIRTUAL,
    METRIC_PROCESS_PAGING_FAULTS,
    METRIC_PROCESS_THREAD_COUNT,
    METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT,
    METRIC_SYSTEM_CPU_TIME,
    METRIC_SYSTEM_CPU_UTILIZATION,
    METRIC_SYSTEM_MEMORY_LIMIT,
    METRIC_SYSTEM_MEMORY_USAGE,
    METRIC_SYSTEM_MEMORY_UTILIZATION,
    METRIC_SYSTEM_NETWORK_ERRORS,
    METRIC_SYSTEM_NETWORK_IO,
    METRIC_SYSTEM_NETWORK_PACKET_COUNT,
    METRIC_SYSTEM_NETWORK_PACKET_DROPPED,
    METRIC_SYSTEM_PAGING_FAULTS,
    METRIC_SYSTEM_PAGING_OPERATIONS,
    METRIC_V8JS_GC_DURATION,
    METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE,
    METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE,
    METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE,
    METRIC_V8JS_MEMORY_HEAP_USED,
    METRIC_V8JS_RESOURCE_ACTIVE,
    NETWORK_IO_DIRECTION_VALUE_RECEIVE,
    NETWORK_IO_DIRECTION_VALUE_TRANSMIT,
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
import { Array, ByteSize, Config, type Context, Duration, Effect, FileSystem, Function, flow, HashMap, Layer, Metric, MutableHashMap, MutableRef, Option, Record, Result, Schema, Struct } from 'effect';
import { SystemSamples } from '#/system-samples';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DURATIONS = Metric.exponentialBoundaries({ start: 1e-4, factor: 10, count: 7 });

// --- [TABLES] --------------------------------------------------------------------------

const DELAYS = {
    [METRIC_NODEJS_EVENTLOOP_DELAY_MIN]: (histogram: Histogram) => histogram.min,
    [METRIC_NODEJS_EVENTLOOP_DELAY_MAX]: (histogram: Histogram) => histogram.max,
    [METRIC_NODEJS_EVENTLOOP_DELAY_MEAN]: (histogram: Histogram) => histogram.mean,
    [METRIC_NODEJS_EVENTLOOP_DELAY_STDDEV]: (histogram: Histogram) => histogram.stddev,
    [METRIC_NODEJS_EVENTLOOP_DELAY_P50]: (histogram: Histogram) => histogram.percentile(50),
    [METRIC_NODEJS_EVENTLOOP_DELAY_P90]: (histogram: Histogram) => histogram.percentile(90),
    [METRIC_NODEJS_EVENTLOOP_DELAY_P99]: (histogram: Histogram) => histogram.percentile(99),
} as const;
const EVENTLOOP_STATES = { idle: NODEJS_EVENTLOOP_STATE_VALUE_IDLE, active: NODEJS_EVENTLOOP_STATE_VALUE_ACTIVE } as const satisfies Partial<Record<keyof EventLoopUtilization, string>>;
const HEAP_SPACES = {
    [METRIC_V8JS_MEMORY_HEAP_USED]: 'space_used_size',
    [METRIC_V8JS_MEMORY_HEAP_SPACE_SIZE]: 'space_size',
    [METRIC_V8JS_MEMORY_HEAP_SPACE_AVAILABLE_SIZE]: 'space_available_size',
    [METRIC_V8JS_MEMORY_HEAP_SPACE_PHYSICAL_SIZE]: 'physical_space_size',
} as const satisfies Record<string, Exclude<keyof HeapSpaceInfo, 'space_name'>>;
const GC_HISTOGRAMS = new Map(
    (
        [
            [performanceConstants.NODE_PERFORMANCE_GC_MAJOR, V8JS_GC_TYPE_VALUE_MAJOR],
            [performanceConstants.NODE_PERFORMANCE_GC_MINOR, V8JS_GC_TYPE_VALUE_MINOR],
            [performanceConstants.NODE_PERFORMANCE_GC_INCREMENTAL, V8JS_GC_TYPE_VALUE_INCREMENTAL],
            [performanceConstants.NODE_PERFORMANCE_GC_WEAKCB, V8JS_GC_TYPE_VALUE_WEAKCB],
        ] as const
    ).map(([kind, type]) => [kind, Metric.mapInput(Metric.histogram(METRIC_V8JS_GC_DURATION, { boundaries: DURATIONS, attributes: { [ATTR_V8JS_GC_TYPE]: type } }), flow(Duration.millis, Duration.toSeconds))] as const),
);
const THREADPOOL_HISTOGRAMS = new Map<string | symbol, { readonly queue: Metric.Metric<number, Metric.HistogramState>; readonly run: Metric.Metric<number, Metric.HistogramState> }>(
    Array.map(['crypto', 'fs.cp', 'fs.readfile', 'fs.writefile', 'glob', 'histogram.qrde', 'node_api', 'readdir_recursive', 'node_sqlite3.BackupJob', 'zlib'], (type) => [
        `uv.threadpool.work.${type}`,
        {
            queue: Metric.mapInput(Metric.histogram('nodejs.threadpool.work.queue.duration', { boundaries: DURATIONS, attributes: { 'nodejs.threadpool.work.type': type } }), flow(Duration.millis, Duration.toSeconds)),
            run: Metric.mapInput(Metric.histogram('nodejs.threadpool.work.run.duration', { boundaries: DURATIONS, attributes: { 'nodejs.threadpool.work.type': type } }), flow(Duration.millis, Duration.toSeconds)),
        },
    ]),
);
const CPU_MODES = { user: CPU_MODE_VALUE_USER, nice: CPU_MODE_VALUE_NICE, sys: CPU_MODE_VALUE_SYSTEM, idle: CPU_MODE_VALUE_IDLE, irq: CPU_MODE_VALUE_INTERRUPT } as const satisfies Record<keyof CpuInfo['times'], string>;
const PROCESS_CPU_MODES = { user: CPU_MODE_VALUE_USER, system: CPU_MODE_VALUE_SYSTEM } as const satisfies Record<keyof NodeJS.CpuUsage, string>;
const DIRECTIONS = { receive: NETWORK_IO_DIRECTION_VALUE_RECEIVE, transmit: NETWORK_IO_DIRECTION_VALUE_TRANSMIT } as const;
const DISK_DIRECTIONS = { read: DISK_IO_DIRECTION_VALUE_READ, write: DISK_IO_DIRECTION_VALUE_WRITE } as const;
const PAGING = {
    pageins: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR },
    pageouts: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR },
    swapins: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR },
    swapouts: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR },
} as const;
const FAULTS = { minorPageFault: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR, majorPageFault: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR } as const satisfies Partial<Record<keyof NodeJS.ResourceUsage, string>>;
const SWITCHES = { voluntaryContextSwitches: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY, involuntaryContextSwitches: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY } as const satisfies Partial<Record<keyof NodeJS.ResourceUsage, string>>;

// --- [MODELS] --------------------------------------------------------------------------

const GcEntry = Schema.Struct({ detail: Schema.Struct({ kind: Schema.Int }) });
const Work = Schema.Struct({ enqueued: Schema.Finite, started: Schema.Finite, ended: Schema.Finite });
const NonNegativeBigInt = Schema.BigIntFromString.check(Schema.isGreaterThanOrEqualToBigInt(0n));
const NonNegativeCount = Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThanOrEqualTo(0));
const ProcNetRow = Schema.Tuple([NonNegativeBigInt, NonNegativeCount, NonNegativeCount, NonNegativeCount, Schema.String, Schema.String, Schema.String, Schema.String, NonNegativeBigInt, NonNegativeCount, NonNegativeCount, NonNegativeCount, Schema.String, Schema.String, Schema.String, Schema.String]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseProcNetDev = (table: string): Effect.Success<SystemSamples['Service']['interfaces']> =>
    Array.filterMap(table.split('\n'), (line) => {
        const colon = line.lastIndexOf(':');
        if (colon === -1) {
            return Result.failVoid;
        }
        const name = line.slice(0, colon).trim();
        const columns = line
            .slice(colon + 1)
            .trim()
            .split(/\s+/u);
        const decoded = Schema.decodeUnknownOption(ProcNetRow)(columns);
        if (name === '' || Option.isNone(decoded)) {
            return Result.failVoid;
        }
        const row = decoded.value;
        return Result.succeed({
            name,
            traffic: {
                receive: { bytes: ByteSize.bytes(row[0]), packets: row[1], errors: row[2], dropped: row[3] },
                transmit: { bytes: ByteSize.bytes(row[8]), packets: row[9], errors: row[10], dropped: row[11] },
            },
        });
    });
const readHostSamples = (samples: Option.Option<SystemSamples['Service']>, files: FileSystem.FileSystem) => {
    const interfaces = Option.match(samples, {
        onNone: () =>
            files.readFileString('/proc/net/dev').pipe(
                Effect.map(parseProcNetDev),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<ReturnType<typeof parseProcNetDev>[number]>())),
            ),
        onSome: (host) => host.interfaces,
    });
    return Effect.all({
        interfaces,
        memory: samples.pipe(
            Option.map((host) => host.memory),
            Effect.transposeOption,
        ),
        task: samples.pipe(
            Option.map((host) => host.task),
            Effect.transposeOption,
        ),
        runtime: Effect.sync(() => ({ processors: cpus(), cpu: process.cpuUsage(), thread: process.threadCpuUsage(), usage: process.resourceUsage(), limit: totalmem(), free: freemem(), parallelism: availableParallelism() })),
    });
};
const makeDeltaCounter = (services: Context.Context<never>) => {
    const totals = new Map<string, MutableHashMap.MutableHashMap<HashMap.HashMap<string, string>, number>>();
    return (name: string, attributes: Readonly<Record<string, string>>, total: number) => {
        const series = totals.getOrInsertComputed(name, () => MutableHashMap.empty());
        const key = HashMap.fromIterable(Record.toEntries(attributes));
        const before = MutableHashMap.get(series, key);
        MutableHashMap.set(series, key, total);
        if (Option.isNone(before)) {
            return Option.none<number>();
        }
        const spent = total >= before.value ? total - before.value : total;
        Metric.counter(name, { attributes, incremental: true }).updateUnsafe(spent, services);
        return Option.some(spent);
    };
};
const recordHostCounters = (recordDelta: ReturnType<typeof makeDeltaCounter>, wall: number, { interfaces, memory, task, runtime: { processors, cpu, thread, usage, parallelism } }: Effect.Success<ReturnType<typeof readHostSamples>>, services: Context.Context<never>) => {
    for (const [index, { times }] of processors.entries()) {
        const modes = Option.getOrElse(
            Option.all(
                Record.collect(CPU_MODES, (field, mode) => {
                    const attributes = { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: `${index}` };
                    return Option.map(recordDelta(METRIC_SYSTEM_CPU_TIME, attributes, Duration.toSeconds(Duration.millis(times[field]))), (spent) => ({ attributes, spent }));
                }),
            ),
            Array.empty,
        );
        const busy = Math.sumPrecise(modes.map(({ spent }) => spent));
        for (const { attributes, spent } of modes) {
            Metric.gauge(METRIC_SYSTEM_CPU_UTILIZATION, { attributes }).updateUnsafe(busy === 0 ? 0 : spent / busy, services);
        }
    }
    for (const [field, mode] of Record.toEntries(PROCESS_CPU_MODES)) {
        const attributes = { [ATTR_CPU_MODE]: mode };
        const spent = recordDelta(METRIC_PROCESS_CPU_TIME, attributes, Duration.toSeconds(Duration.fromInputUnsafe({ microseconds: cpu[field] })));
        if (Option.isSome(spent)) {
            Metric.gauge(METRIC_PROCESS_CPU_UTILIZATION, { attributes }).updateUnsafe(wall > 0 ? spent.value / wall / parallelism : 0, services);
        }
        recordDelta('nodejs.eventloop.cpu.time', attributes, Duration.toSeconds(Duration.fromInputUnsafe({ microseconds: thread[field] })));
    }
    if (Option.isSome(memory)) {
        recordDelta(METRIC_SYSTEM_PAGING_FAULTS, {}, memory.value.faults);
        for (const [field, attributes] of Record.toEntries(PAGING)) {
            recordDelta(METRIC_SYSTEM_PAGING_OPERATIONS, attributes, memory.value[field]);
        }
    }
    for (const { name, traffic } of interfaces) {
        for (const [direction, counters] of Record.toEntries(traffic)) {
            const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: name, [ATTR_NETWORK_IO_DIRECTION]: DIRECTIONS[direction] };
            recordDelta(METRIC_SYSTEM_NETWORK_IO, attributes, ByteSize.toUnit(counters.bytes, 'B'));
            recordDelta(METRIC_SYSTEM_NETWORK_PACKET_COUNT, attributes, counters.packets);
            recordDelta(METRIC_SYSTEM_NETWORK_ERRORS, attributes, counters.errors);
            recordDelta(METRIC_SYSTEM_NETWORK_PACKET_DROPPED, attributes, counters.dropped);
        }
    }
    for (const [field, type] of Record.toEntries(FAULTS)) {
        recordDelta(METRIC_PROCESS_PAGING_FAULTS, { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: type }, usage[field]);
    }
    for (const [field, type] of Record.toEntries(SWITCHES)) {
        recordDelta(METRIC_PROCESS_CONTEXT_SWITCHES, { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: type }, usage[field]);
    }
    if (Option.isSome(task)) {
        for (const [direction, bytes] of Record.toEntries(task.value.disk)) {
            recordDelta(METRIC_PROCESS_DISK_IO, { [ATTR_DISK_IO_DIRECTION]: DISK_DIRECTIONS[direction] }, ByteSize.toUnit(bytes, 'B'));
        }
    }
};
const sampleSnapshot = Effect.fnUntraced(function* (reading: ReturnType<typeof readHostSamples>, delay: Histogram, loop: MutableRef.MutableRef<EventLoopUtilization>, resources: MutableRef.MutableRef<ReadonlySet<string>>, recordDelta: ReturnType<typeof makeDeltaCounter>, services: Context.Context<never>) {
    const host = yield* reading;
    const now = performance.eventLoopUtilization();
    const elapsed = performance.eventLoopUtilization(now, MutableRef.getAndSet(loop, now));
    const active = Record.map(Array.groupBy(process.getActiveResourcesInfo(), Function.identity), Struct.get('length'));
    const seen = MutableRef.updateAndGet(resources, (previous) => previous.union(new Set(Record.keys(active))));
    if (delay.count > 0) {
        for (const [name, read] of Record.toEntries(DELAYS)) {
            Metric.gauge(name).updateUnsafe(Duration.toSeconds(Duration.fromInputUnsafe({ nanoseconds: read(delay) })), services);
        }
    }
    delay.reset();
    Metric.gauge(METRIC_NODEJS_EVENTLOOP_UTILIZATION).updateUnsafe(elapsed.utilization, services);
    for (const [field, state] of Record.toEntries(EVENTLOOP_STATES)) {
        Metric.counter(METRIC_NODEJS_EVENTLOOP_TIME, { attributes: { [ATTR_NODEJS_EVENTLOOP_STATE]: state }, incremental: true }).updateUnsafe(Duration.toSeconds(Duration.millis(elapsed[field])), services);
    }
    for (const space of getHeapSpaceStatistics()) {
        const attributes = { [ATTR_V8JS_HEAP_SPACE_NAME]: space.space_name };
        for (const [name, field] of Record.toEntries(HEAP_SPACES)) {
            Metric.gauge(name, { attributes }).updateUnsafe(space[field], services);
        }
    }
    for (const type of seen) {
        Metric.gauge(METRIC_V8JS_RESOURCE_ACTIVE, { attributes: { [ATTR_V8JS_RESOURCE_TYPE]: type } }).updateUnsafe(active[type] ?? 0, services);
    }
    Metric.gauge(METRIC_PROCESS_MEMORY_USAGE).updateUnsafe(process.memoryUsage.rss(), services);
    recordHostCounters(recordDelta, Duration.toSeconds(Duration.millis(elapsed.idle + elapsed.active)), host, services);
    const {
        memory,
        task,
        runtime: { limit, free },
    } = host;
    const used = Option.match(memory, { onNone: () => limit - free, onSome: (statistics) => ByteSize.toUnit(statistics.used, 'B') });
    Metric.gauge(METRIC_SYSTEM_MEMORY_LIMIT).updateUnsafe(limit, services);
    for (const [state, bytes] of [
        [SYSTEM_MEMORY_STATE_VALUE_USED, used],
        [SYSTEM_MEMORY_STATE_VALUE_AVAILABLE, limit - used],
    ] as const) {
        const attributes = { [ATTR_SYSTEM_MEMORY_STATE]: state };
        Metric.gauge(METRIC_SYSTEM_MEMORY_USAGE, { attributes }).updateUnsafe(bytes, services);
        Metric.gauge(METRIC_SYSTEM_MEMORY_UTILIZATION, { attributes }).updateUnsafe(limit > 0 ? bytes / limit : 0, services);
    }
    if (Option.isSome(task)) {
        Metric.gauge(METRIC_PROCESS_THREAD_COUNT).updateUnsafe(task.value.threads, services);
        Metric.gauge(METRIC_PROCESS_MEMORY_VIRTUAL).updateUnsafe(ByteSize.toUnit(task.value.virtual, 'B'), services);
        Metric.gauge('process.memory.footprint').updateUnsafe(ByteSize.toUnit(task.value.footprint, 'B'), services);
        Metric.gauge(METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT).updateUnsafe(task.value.descriptors, services);
    }
});
const observeGc = (services: Context.Context<never>) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const observer = new PerformanceObserver((list) => {
                for (const entry of list.getEntries()) {
                    const decoded = Schema.decodeUnknownOption(GcEntry)(entry);
                    if (Option.isSome(decoded)) {
                        GC_HISTOGRAMS.get(decoded.value.detail.kind)?.updateUnsafe(entry.duration, services);
                    }
                }
            });
            observer.observe({ entryTypes: ['gc'] });
            return observer;
        }),
        (observer) => Effect.sync(() => observer.disconnect()),
    );
const observeThreadpool = (services: Context.Context<never>) => {
    const onWork = (message: unknown, name: string | symbol) => {
        const histograms = THREADPOOL_HISTOGRAMS.get(name);
        if (histograms === undefined) {
            return;
        }
        const decoded = Schema.decodeUnknownOption(Work)(message);
        if (Option.isNone(decoded)) {
            return;
        }
        const { enqueued, started, ended } = decoded.value;
        histograms.queue.updateUnsafe(started - enqueued, services);
        histograms.run.updateUnsafe(ended - started, services);
    };
    return Effect.acquireRelease(
        Effect.sync(() => {
            for (const name of THREADPOOL_HISTOGRAMS.keys()) {
                subscribe(name, onWork);
            }
        }),
        () =>
            Effect.sync(() => {
                for (const name of THREADPOOL_HISTOGRAMS.keys()) {
                    unsubscribe(name, onWork);
                }
            }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtimeMetrics = (options?: { readonly interval?: Duration.Input | undefined }) =>
    Effect.gen(function* () {
        const interval =
            options?.interval ??
            (yield* Config.Int('OTEL_METRIC_EXPORT_INTERVAL').pipe(
                Effect.filterOrFail((ms) => ms > 0),
                Effect.map(Duration.millis),
                Effect.orElseSucceed(() => Duration.minutes(1)),
            ));
        const [services, samples, files, delay] = yield* Effect.all([
            Effect.context<never>(),
            Effect.serviceOption(SystemSamples),
            FileSystem.FileSystem,
            Effect.acquireDisposable(
                Effect.sync(() => {
                    const histogram = monitorEventLoopDelay();
                    histogram.enable();
                    return histogram;
                }),
            ),
        ]);
        const reading = readHostSamples(samples, files);
        const loop = yield* Effect.sync(() => MutableRef.make(performance.eventLoopUtilization()));
        const resources = MutableRef.make<ReadonlySet<string>>(new Set());
        const recordDelta = makeDeltaCounter(services);
        yield* observeGc(services);
        yield* observeThreadpool(services);
        yield* Effect.map(reading, (host) => {
            MutableRef.set(loop, performance.eventLoopUtilization());
            delay.reset();
            recordHostCounters(recordDelta, 0, host, services);
        }).pipe(
            Effect.catch((error) => Effect.logWarning('runtime metrics baseline failed', error)),
            Effect.andThen(
                Effect.sleep(interval).pipe(
                    Effect.andThen(sampleSnapshot(reading, delay, loop, resources, recordDelta, services)),
                    Effect.catch((error) => Effect.logWarning('runtime metrics sample failed', error)),
                    Effect.forever,
                ),
            ),
            Effect.forkScoped,
        );
    }).pipe(Layer.effectDiscard);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runtimeMetrics };
