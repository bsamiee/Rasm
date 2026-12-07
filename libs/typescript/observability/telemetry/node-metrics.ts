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
import { Array, ByteSize, Cause, Clock, Context, Duration, Effect, FileSystem, Function, Layer, Metric, MutableRef, Option, type PlatformError, Record } from 'effect';
import { OsCounters } from '#/os-counters';

// --- [TYPES] ---------------------------------------------------------------------------

type MetricScope = 'fibers' | 'runtime' | 'process' | 'system';
type MetricSpec = readonly [method: 'createObservableCounter' | 'createObservableGauge' | 'createObservableUpDownCounter', name: string, description: string, unit: string, valueType: ValueType];

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCOPES: readonly MetricScope[] = ['fibers', 'runtime', 'process', 'system'];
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
const PROCESS_METRICS = {
    cpuTime: ['createObservableCounter', METRIC_PROCESS_CPU_TIME, 'Total CPU seconds broken down by different CPU modes.', 's', ValueType.DOUBLE],
    cpuUtilization: ['createObservableGauge', METRIC_PROCESS_CPU_UTILIZATION, 'Difference in process.cpu.time since the last measurement, divided by the elapsed time and number of CPUs available to the process.', '1', ValueType.DOUBLE],
    memoryUsage: ['createObservableUpDownCounter', METRIC_PROCESS_MEMORY_USAGE, 'The amount of physical memory in use.', 'By', ValueType.INT],
    memoryVirtual: ['createObservableUpDownCounter', METRIC_PROCESS_MEMORY_VIRTUAL, 'The amount of committed virtual memory.', 'By', ValueType.INT],
    pagingFaults: ['createObservableCounter', METRIC_PROCESS_PAGING_FAULTS, 'Number of page faults the process has made.', '{fault}', ValueType.INT],
    contextSwitches: ['createObservableCounter', METRIC_PROCESS_CONTEXT_SWITCHES, 'Number of times the process has been context switched.', '{context_switch}', ValueType.INT],
    diskIo: ['createObservableCounter', METRIC_PROCESS_DISK_IO, 'Disk bytes transferred.', 'By', ValueType.INT],
    threadCount: ['createObservableUpDownCounter', METRIC_PROCESS_THREAD_COUNT, 'Process threads count.', '{thread}', ValueType.INT],
    fileDescriptors: ['createObservableUpDownCounter', METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, 'Number of UNIX file descriptors in use by the process.', '{file_descriptor}', ValueType.INT],
    uptime: ['createObservableGauge', METRIC_PROCESS_UPTIME, 'The time the process has been running.', 's', ValueType.DOUBLE],
} as const satisfies Record.ReadonlyRecord<string, MetricSpec>;
const SYSTEM_METRICS = {
    cpuTime: ['createObservableCounter', METRIC_SYSTEM_CPU_TIME, 'Seconds each logical CPU spent on each mode.', 's', ValueType.DOUBLE],
    cpuUtilization: ['createObservableGauge', METRIC_SYSTEM_CPU_UTILIZATION, 'For each logical CPU, the utilization is calculated as the change in cumulative CPU time (cpu.time) over a measurement interval, divided by the elapsed time.', '1', ValueType.DOUBLE],
    memoryLimit: ['createObservableUpDownCounter', METRIC_SYSTEM_MEMORY_LIMIT, 'Total virtual memory available in the system.', 'By', ValueType.INT],
    memoryUsage: ['createObservableUpDownCounter', METRIC_SYSTEM_MEMORY_USAGE, 'Reports memory by state.', 'By', ValueType.INT],
    memoryUtilization: ['createObservableGauge', METRIC_SYSTEM_MEMORY_UTILIZATION, 'Fraction of memory bytes by state.', '1', ValueType.DOUBLE],
    pagingFaults: ['createObservableCounter', METRIC_SYSTEM_PAGING_FAULTS, 'The number of page faults.', '{fault}', ValueType.INT],
    pagingOperations: ['createObservableCounter', METRIC_SYSTEM_PAGING_OPERATIONS, 'The number of paging operations.', '{operation}', ValueType.INT],
    networkIo: ['createObservableCounter', METRIC_SYSTEM_NETWORK_IO, 'The number of bytes transmitted and received.', 'By', ValueType.INT],
    networkPackets: ['createObservableCounter', METRIC_SYSTEM_NETWORK_PACKET_COUNT, 'The number of packets transferred.', '{packet}', ValueType.INT],
    networkErrors: ['createObservableCounter', METRIC_SYSTEM_NETWORK_ERRORS, 'Count of network errors detected.', '{error}', ValueType.INT],
    networkDropped: ['createObservableCounter', METRIC_SYSTEM_NETWORK_PACKET_DROPPED, 'Count of packets that are dropped or discarded even though there was no error.', '{packet}', ValueType.INT],
    uptime: ['createObservableGauge', METRIC_SYSTEM_UPTIME, 'The time the system has been running.', 's', ValueType.DOUBLE],
} as const satisfies Record.ReadonlyRecord<string, MetricSpec>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const createInstrument =
    (meter: Meter) =>
    ([method, name, description, unit, valueType]: MetricSpec): Observable =>
        meter[method](name, { description, unit, valueType });

const observeDefined = <A>(value: A | undefined, observe: (defined: A) => void): void => {
    Option.toArray(Option.fromUndefinedOr(value)).forEach(observe);
};

const readOptionalProbe = <A>(probe: Effect.Effect<A, PlatformError.PlatformError> | undefined, name: string): Effect.Effect<Option.Option<A>> =>
    probe === undefined
        ? Effect.succeedNone
        : probe.pipe(
              Effect.asSome,
              Effect.catchCause((cause) => (Cause.hasInterruptsOnly(cause) ? Effect.interrupt : Effect.logWarning('OS counter probe failed', cause).pipe(Effect.annotateLogs({ probe: name }), Effect.as(Option.none<A>())))),
          );

const registerBatch = (meter: Meter, services: Context.Context<never>, signal: AbortSignal, observables: readonly Observable[], observe: (result: BatchObservableResult) => Effect.Effect<void>) => {
    const callback = (result: BatchObservableResult) => Effect.runPromiseWith(services)(observe(result), { signal });
    const list = [...observables];
    return Effect.acquireRelease(
        Effect.sync(() => meter.addBatchObservableCallback(callback, list)),
        Function.constant(Effect.sync(() => meter.removeBatchObservableCallback(callback, list))),
    );
};

const observeProcessMetrics = (
    result: BatchObservableResult,
    instruments: Record.ReadonlyRecord<keyof typeof PROCESS_METRICS, Observable>,
    current: { readonly at: bigint; readonly cpu: NodeJS.CpuUsage },
    previous: Option.Option<{ readonly at: bigint; readonly cpu: NodeJS.CpuUsage }>,
    processCounters: Option.Option<Effect.Success<NonNullable<OsCounters['Service']['process']>>>,
): void => {
    const priorSample = previous.pipe(
        Option.filter((prior) => current.at > prior.at),
        Option.map((prior) => ({ cpu: prior.cpu, elapsedSeconds: Duration.toSeconds(Duration.nanos(current.at - prior.at)) })),
        Option.filter(({ elapsedSeconds }) => elapsedSeconds > 0),
    );
    const parallelism = availableParallelism();
    const usage = process.resourceUsage();
    Record.toEntries(PROCESS_CPU_MODES).forEach(([field, mode]) => {
        const attributes = { [ATTR_CPU_MODE]: mode };
        result.observe(instruments.cpuTime, Duration.toSeconds({ microseconds: current.cpu[field] }), attributes);
        Option.toArray(priorSample).forEach(({ cpu, elapsedSeconds }) => {
            result.observe(instruments.cpuUtilization, Duration.toSeconds({ microseconds: Math.max(0, current.cpu[field] - cpu[field]) }) / elapsedSeconds / parallelism, attributes);
        });
    });
    result.observe(instruments.memoryUsage, process.memoryUsage.rss());
    result.observe(instruments.uptime, process.uptime());
    Record.toEntries(FAULTS).forEach(([field, type]) => result.observe(instruments.pagingFaults, usage[field], { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: type }));
    Record.toEntries(SWITCHES).forEach(([field, type]) => result.observe(instruments.contextSwitches, usage[field], { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: type }));
    Option.toArray(processCounters).forEach(({ threads, virtual, descriptors, disk }) => {
        observeDefined(threads, (count) => result.observe(instruments.threadCount, count));
        observeDefined(virtual, (bytes) => result.observe(instruments.memoryVirtual, ByteSize.toUnit(bytes, 'B')));
        observeDefined(descriptors, (count) => result.observe(instruments.fileDescriptors, count));
        observeDefined(disk, (io) => Record.toEntries(io).forEach(([direction, bytes]) => result.observe(instruments.diskIo, ByteSize.toUnit(bytes, 'B'), { [ATTR_DISK_IO_DIRECTION]: DISK_DIRECTIONS[direction] })));
    });
};

const observeSystemMetrics = (
    result: BatchObservableResult,
    instruments: Record.ReadonlyRecord<keyof typeof SYSTEM_METRICS, Observable>,
    processors: readonly CpuInfo[],
    previous: Option.Option<readonly CpuInfo[]>,
    memoryCounters: Option.Option<Effect.Success<NonNullable<OsCounters['Service']['memory']>>>,
    interfaceCounters: Option.Option<Effect.Success<NonNullable<OsCounters['Service']['interfaces']>>>,
): void => {
    const cpuModes = Record.toEntries(CPU_MODES);
    const cpuRows = processors.flatMap(({ times }, index) => {
        const prior = Option.getOrUndefined(previous)?.[index]?.times;
        const deltas = prior === undefined ? undefined : cpuModes.map(([field]) => Math.max(0, times[field] - prior[field]));
        const total = deltas === undefined ? 0 : Math.sumPrecise(deltas);
        return cpuModes.map(([field, mode], modeIndex) => ({
            attributes: { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: index },
            seconds: Duration.toSeconds(Duration.millis(times[field])),
            utilization: deltas !== undefined && total > 0 ? (deltas[modeIndex] ?? 0) / total : undefined,
        }));
    });
    cpuRows.forEach(({ attributes, seconds, utilization }) => {
        result.observe(instruments.cpuTime, seconds, attributes);
        observeDefined(utilization, (value) => result.observe(instruments.cpuUtilization, value, attributes));
    });
    const limit = totalmem();
    const used = Math.min(
        limit,
        memoryCounters.pipe(
            Option.flatMapNullishOr(({ used: bytes }) => bytes),
            Option.map(ByteSize.toUnit('B')),
            Option.getOrElse(() => Math.max(0, limit - freemem())),
        ),
    );
    result.observe(instruments.memoryLimit, limit);
    result.observe(instruments.uptime, uptime());
    Record.toEntries({ [SYSTEM_MEMORY_STATE_VALUE_USED]: used, [SYSTEM_MEMORY_STATE_VALUE_AVAILABLE]: limit - used }).forEach(([state, bytes]) => {
        result.observe(instruments.memoryUsage, bytes, { [ATTR_SYSTEM_MEMORY_STATE]: state });
        observeDefined(limit > 0 ? bytes / limit : undefined, (ratio) => result.observe(instruments.memoryUtilization, ratio, { [ATTR_SYSTEM_MEMORY_STATE]: state }));
    });
    memoryCounters
        .pipe(
            Option.flatMapNullishOr(({ paging: counters }) => counters),
            Option.toArray,
        )
        .forEach((counters) => {
            result.observe(instruments.pagingFaults, counters.faults);
            Record.toEntries(PAGING).forEach(([field, attributes]) => result.observe(instruments.pagingOperations, counters[field], attributes));
        });
    const trafficRows = Option.getOrElse(interfaceCounters, Array.empty).flatMap(({ name, traffic }) => Record.collect(traffic, (direction, counters) => ({ name, direction, counters })));
    trafficRows.forEach(({ name, direction, counters }) => {
        const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: name, [ATTR_NETWORK_IO_DIRECTION]: NETWORK_DIRECTIONS[direction] };
        result.observe(instruments.networkIo, ByteSize.toUnit(counters.bytes, 'B'), attributes);
        result.observe(instruments.networkPackets, counters.packets, attributes);
        result.observe(instruments.networkErrors, counters.errors, attributes);
        result.observe(instruments.networkDropped, counters.dropped, attributes);
    });
};

const resolveCountersService = Effect.fnUntraced(function* () {
    const existing = yield* Effect.serviceOption(OsCounters);
    const linuxCounters = Effect.serviceOption(FileSystem.FileSystem).pipe(
        Effect.flatMap((files) =>
            files.pipe(
                Option.map((fs) => OsCounters.linux.pipe(Layer.build, Effect.provideService(FileSystem.FileSystem, fs), Effect.map(Context.get(OsCounters)))),
                Effect.transposeOption,
            ),
        ),
        Effect.map(Option.getOrUndefined),
    );
    return yield* Option.match(existing, {
        onSome: (service) => Effect.succeed<OsCounters['Service'] | undefined>(service),
        onNone: () => (process.platform === 'linux' ? linuxCounters : Effect.undefined),
    });
});

const registerHostObservables = Effect.fnUntraced(function* (meterProvider: MeterProvider, collectProcess: boolean, collectSystem: boolean) {
    const [services, service, signal] = yield* Effect.all([Effect.context<never>(), resolveCountersService(), Effect.abortSignal]);
    const meter = meterProvider.getMeter('@rasm/telemetry');
    const attach = <K extends string, Sample>(specs: Record.ReadonlyRecord<K, MetricSpec>, sample: () => Effect.Effect<Sample>, observe: (result: BatchObservableResult, instruments: Record.ReadonlyRecord<K, Observable>, current: Sample, previous: Option.Option<Sample>) => Effect.Effect<void>) => {
        const instruments = Record.map(specs, createInstrument(meter));
        const previousRef = MutableRef.make<Option.Option<Sample>>(Option.none());
        return registerBatch(
            meter,
            services,
            signal,
            Record.values(instruments),
            Effect.fnUntraced(function* (result) {
                const current = yield* sample();
                yield* observe(result, instruments, current, MutableRef.getAndSet(previousRef, Option.some(current)));
            }),
        );
    };
    yield* attach(
        PROCESS_METRICS,
        () => Effect.map(Clock.monotonicTimeNanos, (at) => ({ at, cpu: process.cpuUsage() })),
        (result, instruments, current, previous) => Effect.map(readOptionalProbe(service?.process, 'process'), (processData) => observeProcessMetrics(result, instruments, current, previous, processData)),
    ).pipe(Effect.when(Effect.succeed(collectProcess)));
    yield* attach(
        SYSTEM_METRICS,
        () => Effect.sync(cpus),
        (result, instruments, current, previous) =>
            Effect.all([readOptionalProbe(service?.memory, 'memory'), readOptionalProbe(service?.interfaces, 'interfaces')], { concurrency: 'unbounded' }).pipe(Effect.map(([memoryData, interfaceData]) => observeSystemMetrics(result, instruments, current, previous, memoryData, interfaceData))),
    ).pipe(Effect.when(Effect.succeed(collectSystem)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const registerRuntimeMetrics = Effect.fnUntraced(function* (meterProvider: MeterProvider, precision?: number) {
    const loaded = yield* Effect.tryPromise({
        try: () => Promise.all([import('@opentelemetry/instrumentation'), import('@opentelemetry/instrumentation-runtime-node')]),
        catch: (cause) => new Cause.UnknownError(cause, 'Node runtime metrics instrumentation unavailable'),
    }).pipe(
        Effect.tapError((error) => Effect.logWarning('Node runtime metrics instrumentation unavailable', Cause.fail(error))),
        Effect.option,
    );
    yield* loaded.pipe(
        Option.map(([{ registerInstrumentations }, { RuntimeNodeInstrumentation }]) =>
            Effect.acquireRelease(
                Effect.sync(() => registerInstrumentations({ instrumentations: [new RuntimeNodeInstrumentation({ enabled: false, ...(precision === undefined ? undefined : { monitoringPrecision: precision }) })], meterProvider })),
                (unregister) => Effect.sync(unregister),
            ),
        ),
        Effect.transposeOption,
    );
});

const layer = (options?: { readonly collect?: readonly MetricScope[] | undefined; readonly meterProvider?: MeterProvider | undefined; readonly monitoringPrecision?: number | undefined }): Layer.Layer<never> => {
    const selected = new Set(options?.collect ?? SCOPES);
    const hasFibers = selected.has('fibers');
    const hasRuntime = selected.has('runtime');
    const hasProcess = selected.has('process');
    const hasSystem = selected.has('system');
    const otel = Effect.gen(function* () {
        const meterProvider = options?.meterProvider ?? metrics.getMeterProvider();
        yield* registerRuntimeMetrics(meterProvider, options?.monitoringPrecision).pipe(Effect.when(Effect.succeed(hasRuntime)));
        yield* registerHostObservables(meterProvider, hasProcess, hasSystem).pipe(Effect.when(Effect.succeed(hasProcess || hasSystem)));
    }).pipe(Layer.effectDiscard);
    const activeLayer = hasFibers ? Layer.merge(Metric.enableRuntimeMetricsLayer, otel) : otel;
    const fibersOnly = hasFibers ? Metric.enableRuntimeMetricsLayer : Layer.empty;
    return !hasRuntime && !hasProcess && !hasSystem ? fibersOnly : activeLayer;
};

const NodeMetrics = { layer } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeMetrics };
