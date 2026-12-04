import { availableParallelism, type CpuInfo, cpus, freemem, totalmem, uptime } from 'node:os';
import process from 'node:process';
import { type BatchObservableResult, type Meter, type MeterProvider, metrics, type Observable, ValueType } from '@opentelemetry/api';
import {
    ATTR_CPU_LOGICAL_NUMBER,
    ATTR_CPU_MODE,
    ATTR_DISK_IO_DIRECTION,
    ATTR_NETWORK_INTERFACE_NAME,
    ATTR_NETWORK_IO_DIRECTION,
    ATTR_PROCESS_CONTEXT_SWITCH_TYPE,
    ATTR_SYSTEM_MEMORY_STATE,
    ATTR_SYSTEM_PAGING_DIRECTION,
    ATTR_SYSTEM_PAGING_FAULT_TYPE,
    CPU_MODE_VALUE_IDLE,
    CPU_MODE_VALUE_INTERRUPT,
    CPU_MODE_VALUE_NICE,
    CPU_MODE_VALUE_SYSTEM,
    CPU_MODE_VALUE_USER,
    DISK_IO_DIRECTION_VALUE_READ,
    DISK_IO_DIRECTION_VALUE_WRITE,
    METRIC_PROCESS_CONTEXT_SWITCHES,
    METRIC_PROCESS_CPU_TIME,
    METRIC_PROCESS_CPU_UTILIZATION,
    METRIC_PROCESS_DISK_IO,
    METRIC_PROCESS_MEMORY_USAGE,
    METRIC_PROCESS_MEMORY_VIRTUAL,
    METRIC_PROCESS_PAGING_FAULTS,
    METRIC_PROCESS_THREAD_COUNT,
    METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT,
    METRIC_PROCESS_UPTIME,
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
    METRIC_SYSTEM_UPTIME,
    NETWORK_IO_DIRECTION_VALUE_RECEIVE,
    NETWORK_IO_DIRECTION_VALUE_TRANSMIT,
    PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY,
    PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY,
    SYSTEM_MEMORY_STATE_VALUE_AVAILABLE,
    SYSTEM_MEMORY_STATE_VALUE_USED,
    SYSTEM_PAGING_DIRECTION_VALUE_IN,
    SYSTEM_PAGING_DIRECTION_VALUE_OUT,
    SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR,
    SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR,
} from '@opentelemetry/semantic-conventions/incubating';
import { ByteSize, Cause, Clock, Context, Duration, Effect, FileSystem, Function, Layer, Metric, MutableRef, Option, type PlatformError, Record, Schema } from 'effect';
import { OsCounters } from '#/os-counters';

// --- [TYPES] ---------------------------------------------------------------------------

interface CpuSnapshot {
    readonly at: bigint;
    readonly cpu: NodeJS.CpuUsage;
    readonly processors: readonly CpuInfo[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CPU_MODES = { user: CPU_MODE_VALUE_USER, nice: CPU_MODE_VALUE_NICE, sys: CPU_MODE_VALUE_SYSTEM, idle: CPU_MODE_VALUE_IDLE, irq: CPU_MODE_VALUE_INTERRUPT } as const satisfies Record<keyof CpuInfo['times'], string>;
const PROCESS_CPU_MODES = { user: CPU_MODE_VALUE_USER, system: CPU_MODE_VALUE_SYSTEM } as const satisfies Record<keyof NodeJS.CpuUsage, string>;
const FAULTS = { minorPageFault: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR, majorPageFault: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR } as const satisfies Partial<Record<keyof NodeJS.ResourceUsage, string>>;
const SWITCHES = { voluntaryContextSwitches: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY, involuntaryContextSwitches: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY } as const satisfies Partial<Record<keyof NodeJS.ResourceUsage, string>>;
const DISK_DIRECTIONS = { read: DISK_IO_DIRECTION_VALUE_READ, write: DISK_IO_DIRECTION_VALUE_WRITE } as const;
const NETWORK_DIRECTIONS = { receive: NETWORK_IO_DIRECTION_VALUE_RECEIVE, transmit: NETWORK_IO_DIRECTION_VALUE_TRANSMIT } as const;
const PAGING = {
    pageins: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR },
    pageouts: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR },
    swapins: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR },
    swapouts: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Scope = Schema.Literals(['fibers', 'runtime', 'process', 'system']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const createProcessInstruments = (meter: Meter) => ({
    cpuTime: meter.createObservableCounter(METRIC_PROCESS_CPU_TIME, { description: 'Total CPU seconds broken down by different CPU modes.', unit: 's', valueType: ValueType.DOUBLE }),
    cpuUtilization: meter.createObservableGauge(METRIC_PROCESS_CPU_UTILIZATION, { description: 'Difference in process.cpu.time since the last measurement, divided by the elapsed time and number of CPUs available to the process.', unit: '1', valueType: ValueType.DOUBLE }),
    memoryUsage: meter.createObservableUpDownCounter(METRIC_PROCESS_MEMORY_USAGE, { description: 'The amount of physical memory in use.', unit: 'By', valueType: ValueType.INT }),
    memoryVirtual: meter.createObservableUpDownCounter(METRIC_PROCESS_MEMORY_VIRTUAL, { description: 'The amount of committed virtual memory.', unit: 'By', valueType: ValueType.INT }),
    pagingFaults: meter.createObservableCounter(METRIC_PROCESS_PAGING_FAULTS, { description: 'Number of page faults the process has made.', unit: '{fault}', valueType: ValueType.INT }),
    contextSwitches: meter.createObservableCounter(METRIC_PROCESS_CONTEXT_SWITCHES, { description: 'Number of times the process has been context switched.', unit: '{context_switch}', valueType: ValueType.INT }),
    diskIo: meter.createObservableCounter(METRIC_PROCESS_DISK_IO, { description: 'Disk bytes transferred.', unit: 'By', valueType: ValueType.INT }),
    threadCount: meter.createObservableUpDownCounter(METRIC_PROCESS_THREAD_COUNT, { description: 'Process threads count.', unit: '{thread}', valueType: ValueType.INT }),
    fileDescriptors: meter.createObservableUpDownCounter(METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, { description: 'Number of UNIX file descriptors in use by the process.', unit: '{file_descriptor}', valueType: ValueType.INT }),
    uptime: meter.createObservableGauge(METRIC_PROCESS_UPTIME, { description: 'The time the process has been running.', unit: 's', valueType: ValueType.DOUBLE }),
});

const createSystemInstruments = (meter: Meter) => ({
    cpuTime: meter.createObservableCounter(METRIC_SYSTEM_CPU_TIME, { description: 'Seconds each logical CPU spent on each mode.', unit: 's', valueType: ValueType.DOUBLE }),
    cpuUtilization: meter.createObservableGauge(METRIC_SYSTEM_CPU_UTILIZATION, { description: 'For each logical CPU, the utilization is calculated as the change in cumulative CPU time (cpu.time) over a measurement interval, divided by the elapsed time.', unit: '1', valueType: ValueType.DOUBLE }),
    memoryLimit: meter.createObservableUpDownCounter(METRIC_SYSTEM_MEMORY_LIMIT, { description: 'Total virtual memory available in the system.', unit: 'By', valueType: ValueType.INT }),
    memoryUsage: meter.createObservableUpDownCounter(METRIC_SYSTEM_MEMORY_USAGE, { description: 'Reports memory by state.', unit: 'By', valueType: ValueType.INT }),
    memoryUtilization: meter.createObservableGauge(METRIC_SYSTEM_MEMORY_UTILIZATION, { description: 'Fraction of memory bytes by state.', unit: '1', valueType: ValueType.DOUBLE }),
    pagingFaults: meter.createObservableCounter(METRIC_SYSTEM_PAGING_FAULTS, { description: 'The number of page faults.', unit: '{fault}', valueType: ValueType.INT }),
    pagingOperations: meter.createObservableCounter(METRIC_SYSTEM_PAGING_OPERATIONS, { description: 'The number of paging operations.', unit: '{operation}', valueType: ValueType.INT }),
    networkIo: meter.createObservableCounter(METRIC_SYSTEM_NETWORK_IO, { description: 'The number of bytes transmitted and received.', unit: 'By', valueType: ValueType.INT }),
    networkPackets: meter.createObservableCounter(METRIC_SYSTEM_NETWORK_PACKET_COUNT, { description: 'The number of packets transferred.', unit: '{packet}', valueType: ValueType.INT }),
    networkErrors: meter.createObservableCounter(METRIC_SYSTEM_NETWORK_ERRORS, { description: 'Count of network errors detected.', unit: '{error}', valueType: ValueType.INT }),
    networkDropped: meter.createObservableCounter(METRIC_SYSTEM_NETWORK_PACKET_DROPPED, { description: 'Count of packets that are dropped or discarded even though there was no error.', unit: '{packet}', valueType: ValueType.INT }),
    uptime: meter.createObservableGauge(METRIC_SYSTEM_UPTIME, { description: 'The time the system has been running.', unit: 's', valueType: ValueType.DOUBLE }),
});

const readOptionalProbe = <A>(probe: Effect.Effect<A, PlatformError.PlatformError> | undefined, name: string): Effect.Effect<Option.Option<A>> =>
    probe === undefined
        ? Effect.succeedNone
        : probe.pipe(
              Effect.asSome,
              Effect.catch((error) => Effect.logWarning('OS counter probe failed', Cause.fail(error)).pipe(Effect.annotateLogs({ probe: name }), Effect.as(Option.none<A>()))),
          );

const observeProcessMetrics = (result: BatchObservableResult, instruments: ReturnType<typeof createProcessInstruments>, current: CpuSnapshot, previous: Option.Option<CpuSnapshot>, processCounters: Option.Option<Effect.Success<NonNullable<OsCounters['Service']['process']>>>) => {
    const wallSeconds = Option.match(previous, { onNone: () => 0, onSome: (prior) => Duration.toSeconds(Duration.nanos(current.at - prior.at)) });
    const parallelism = availableParallelism();
    const usage = process.resourceUsage();
    for (const [field, mode] of Record.toEntries(PROCESS_CPU_MODES)) {
        const attributes = { [ATTR_CPU_MODE]: mode };
        result.observe(instruments.cpuTime, Duration.toSeconds({ microseconds: current.cpu[field] }), attributes);
        if (Option.isSome(previous) && wallSeconds > 0) {
            const deltaSeconds = Duration.toSeconds({ microseconds: Math.max(0, current.cpu[field] - previous.value.cpu[field]) });
            result.observe(instruments.cpuUtilization, deltaSeconds / wallSeconds / parallelism, attributes);
        }
    }
    result.observe(instruments.memoryUsage, process.memoryUsage.rss());
    result.observe(instruments.uptime, process.uptime());
    for (const [field, type] of Record.toEntries(FAULTS)) {
        result.observe(instruments.pagingFaults, usage[field], { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: type });
    }
    for (const [field, type] of Record.toEntries(SWITCHES)) {
        result.observe(instruments.contextSwitches, usage[field], { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: type });
    }
    if (Option.isNone(processCounters)) {
        return;
    }
    const { threads, virtual, descriptors, disk } = processCounters.value;
    if (threads !== undefined) {
        result.observe(instruments.threadCount, threads);
    }
    if (virtual !== undefined) {
        result.observe(instruments.memoryVirtual, ByteSize.toUnit(virtual, 'B'));
    }
    if (descriptors !== undefined) {
        result.observe(instruments.fileDescriptors, descriptors);
    }
    if (disk !== undefined) {
        for (const [direction, bytes] of Record.toEntries(disk)) {
            result.observe(instruments.diskIo, ByteSize.toUnit(bytes, 'B'), { [ATTR_DISK_IO_DIRECTION]: DISK_DIRECTIONS[direction] });
        }
    }
};

const observeLogicalCpu = (result: BatchObservableResult, instruments: ReturnType<typeof createSystemInstruments>, index: number, times: CpuInfo['times'], priorTimes: Option.Option<CpuInfo['times']>) => {
    for (const [field, mode] of Record.toEntries(CPU_MODES)) {
        result.observe(instruments.cpuTime, Duration.toSeconds(Duration.millis(times[field])), { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: index });
    }
    if (Option.isNone(priorTimes)) {
        return;
    }
    const deltas = Record.toEntries(CPU_MODES).map(([field, mode]) => ({ mode, spent: Math.max(0, times[field] - priorTimes.value[field]) }));
    const total = Math.sumPrecise(deltas.map(({ spent }) => spent));
    for (const { mode, spent } of deltas) {
        result.observe(instruments.cpuUtilization, total > 0 ? spent / total : 0, { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: index });
    }
};

const observeSystemMetrics = (
    result: BatchObservableResult,
    instruments: ReturnType<typeof createSystemInstruments>,
    current: CpuSnapshot,
    previous: Option.Option<CpuSnapshot>,
    memoryCounters: Option.Option<Effect.Success<NonNullable<OsCounters['Service']['memory']>>>,
    interfaceCounters: Option.Option<Effect.Success<NonNullable<OsCounters['Service']['interfaces']>>>,
) => {
    for (const [index, { times }] of current.processors.entries()) {
        observeLogicalCpu(
            result,
            instruments,
            index,
            times,
            Option.flatMap(previous, (snap) => Option.fromUndefinedOr(snap.processors[index]?.times)),
        );
    }
    const limit = totalmem();
    const used = Option.match(
        Option.flatMap(memoryCounters, ({ used: bytes }) => Option.fromUndefinedOr(bytes)),
        { onNone: () => Math.max(0, limit - freemem()), onSome: ByteSize.toUnit('B') },
    );
    result.observe(instruments.memoryLimit, limit);
    result.observe(instruments.uptime, uptime());
    for (const [state, bytes] of Record.toEntries({ [SYSTEM_MEMORY_STATE_VALUE_USED]: used, [SYSTEM_MEMORY_STATE_VALUE_AVAILABLE]: Math.max(0, limit - used) })) {
        result.observe(instruments.memoryUsage, bytes, { [ATTR_SYSTEM_MEMORY_STATE]: state });
        result.observe(instruments.memoryUtilization, limit > 0 ? bytes / limit : 0, { [ATTR_SYSTEM_MEMORY_STATE]: state });
    }
    const paging = Option.flatMap(memoryCounters, ({ paging: counters }) => Option.fromUndefinedOr(counters));
    if (Option.isSome(paging)) {
        result.observe(instruments.pagingFaults, paging.value.faults);
        for (const [field, attributes] of Record.toEntries(PAGING)) {
            result.observe(instruments.pagingOperations, paging.value[field], attributes);
        }
    }
    if (Option.isNone(interfaceCounters)) {
        return;
    }
    for (const { name, traffic } of interfaceCounters.value) {
        for (const [direction, counters] of Record.toEntries(traffic)) {
            const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: name, [ATTR_NETWORK_IO_DIRECTION]: NETWORK_DIRECTIONS[direction] };
            result.observe(instruments.networkIo, ByteSize.toUnit(counters.bytes, 'B'), attributes);
            result.observe(instruments.networkPackets, counters.packets, attributes);
            result.observe(instruments.networkErrors, counters.errors, attributes);
            result.observe(instruments.networkDropped, counters.dropped, attributes);
        }
    }
};

const resolveOsCounters = Effect.fnUntraced(function* () {
    const existing = yield* Effect.serviceOption(OsCounters);
    if (Option.isSome(existing) || process.platform !== 'linux') {
        return existing;
    }
    const files = yield* Effect.serviceOption(FileSystem.FileSystem);
    if (Option.isNone(files)) {
        return Option.none<OsCounters['Service']>();
    }
    const built = yield* Layer.build(OsCounters.linux.pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, files.value))));
    return Option.some(Context.get(built, OsCounters));
});

const registerRuntimeInstrumentation = Effect.fnUntraced(function* (meterProvider: MeterProvider, monitoringPrecision: number | undefined) {
    const [{ registerInstrumentations }, { RuntimeNodeInstrumentation }] = yield* Effect.all([Effect.promise(() => import('@opentelemetry/instrumentation')), Effect.promise(() => import('@opentelemetry/instrumentation-runtime-node'))], { concurrency: 'unbounded' });
    yield* Effect.acquireRelease(
        Effect.sync(() => registerInstrumentations({ instrumentations: [new RuntimeNodeInstrumentation(monitoringPrecision === undefined ? undefined : { monitoringPrecision })], meterProvider })),
        (unregister) => Effect.sync(unregister),
    );
});

const registerHostObservables = Effect.fnUntraced(function* (meterProvider: MeterProvider, collectProcess: boolean, collectSystem: boolean) {
    const [services, counters] = yield* Effect.all([Effect.context<never>(), resolveOsCounters()]);
    const meter = meterProvider.getMeter('@rasm/telemetry');
    const processInstruments = collectProcess ? createProcessInstruments(meter) : undefined;
    const systemInstruments = collectSystem ? createSystemInstruments(meter) : undefined;
    const observables: Observable[] = [...(processInstruments === undefined ? [] : Record.values(processInstruments)), ...(systemInstruments === undefined ? [] : Record.values(systemInstruments))];
    const previousRef = MutableRef.make<Option.Option<CpuSnapshot>>(Option.none());
    const observe = Effect.fnUntraced(function* (result: BatchObservableResult) {
        const current: CpuSnapshot = {
            at: collectProcess ? yield* Clock.monotonicTimeNanos : 0n,
            cpu: collectProcess ? process.cpuUsage() : { user: 0, system: 0 },
            processors: collectSystem ? cpus() : [],
        };
        const previous = MutableRef.getAndSet(previousRef, Option.some(current));
        const service = Option.getOrUndefined(counters);
        const [processData, memoryData, interfaceData] = yield* Effect.all(
            [collectProcess ? readOptionalProbe(service?.process, 'process') : Effect.succeedNone, collectSystem ? readOptionalProbe(service?.memory, 'memory') : Effect.succeedNone, collectSystem ? readOptionalProbe(service?.interfaces, 'interfaces') : Effect.succeedNone],
            { concurrency: 'unbounded' },
        );
        if (processInstruments !== undefined) {
            observeProcessMetrics(result, processInstruments, current, previous, processData);
        }
        if (systemInstruments !== undefined) {
            observeSystemMetrics(result, systemInstruments, current, previous, memoryData, interfaceData);
        }
    });
    const callback = (result: BatchObservableResult) => Effect.runPromiseWith(services)(observe(result));
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            meter.addBatchObservableCallback(callback, observables);
        }),
        Function.constant(
            Effect.sync(() => {
                meter.removeBatchObservableCallback(callback, observables);
            }),
        ),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = (options?: { readonly collect?: readonly (typeof Scope.Type)[] | undefined; readonly meterProvider?: MeterProvider | undefined; readonly monitoringPrecision?: number | undefined }): Layer.Layer<never> => {
    const selected = new Set(options?.collect ?? Scope.literals);
    const hasFibers = selected.has('fibers');
    const hasRuntime = selected.has('runtime');
    const hasProcess = selected.has('process');
    const hasSystem = selected.has('system');
    if (!hasRuntime && !hasProcess && !hasSystem) {
        return hasFibers ? Metric.enableRuntimeMetricsLayer : Layer.empty;
    }
    const otel = Effect.gen(function* () {
        const meterProvider = options?.meterProvider ?? metrics.getMeterProvider();
        if (hasRuntime) {
            yield* registerRuntimeInstrumentation(meterProvider, options?.monitoringPrecision);
        }
        if (hasProcess || hasSystem) {
            yield* registerHostObservables(meterProvider, hasProcess, hasSystem);
        }
    }).pipe(Layer.effectDiscard);
    return hasFibers ? Layer.merge(Metric.enableRuntimeMetricsLayer, otel) : otel;
};

const NodeMetrics = { Scope, layer } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeMetrics };
