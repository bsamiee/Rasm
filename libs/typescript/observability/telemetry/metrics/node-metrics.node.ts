import { availableParallelism, cpus, freemem, totalmem, uptime } from 'node:os';
import process from 'node:process';
import { type Attributes, type BatchObservableResult, type Meter, type MeterProvider, metrics, ValueType } from '@opentelemetry/api';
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
    PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY,
    PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY,
    SYSTEM_MEMORY_STATE_VALUE_AVAILABLE,
    SYSTEM_MEMORY_STATE_VALUE_USED,
    SYSTEM_PAGING_DIRECTION_VALUE_IN,
    SYSTEM_PAGING_DIRECTION_VALUE_OUT,
    SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR,
    SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR,
} from '@opentelemetry/semantic-conventions/incubating';
import { Array, ByteSize, Cause, Clock, Duration, Effect, FileSystem, Layer, Metric, MutableRef, Option, type PlatformError, Record, Struct, Tuple } from 'effect';
import { OsCounters } from '#/metrics/os-counters';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCOPES = ['fibers', 'runtime', 'process', 'system'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const probe = <A>(name: string, read: Option.Option<Effect.Effect<A, PlatformError.PlatformError>>) =>
    read.pipe(
        Effect.transposeOption,
        Effect.catch((error) => Effect.logWarning('OS counter probe failed', Cause.fail(error)).pipe(Effect.annotateLogs({ probe: name }), Effect.as(Option.none<A>()))),
    );

const collector = <K extends string, Sample>({
    specs,
    sample,
    observe,
}: {
    readonly specs: Record.ReadonlyRecord<K, readonly [method: Extract<keyof Meter, `createObservable${string}`>, name: string, description: string, unit: string, valueType: ValueType]>;
    readonly sample: (counters: Option.Option<OsCounters['Service']>) => Effect.Effect<Sample>;
    readonly observe: (current: Sample, previous: Option.Option<Sample>) => readonly (readonly [instrument: K, value: number, attributes?: Attributes])[];
}) =>
    Effect.fnUntraced(function* (meterProvider: MeterProvider) {
        const [context, signal, existing, files] = yield* Effect.all([Effect.context<never>(), Effect.abortSignal, Effect.serviceOption(OsCounters), Effect.serviceOption(FileSystem.FileSystem)]);
        const counters = yield* Option.match(existing, {
            onSome: Effect.succeedSome,
            onNone: () =>
                (process.platform === 'linux' ? files : Option.none()).pipe(
                    Option.map((fs) => Effect.provideService(OsCounters.make, FileSystem.FileSystem, fs)),
                    Effect.transposeOption,
                ),
        });
        const meter = meterProvider.getMeter('@rasm/telemetry');
        const instruments = Record.map(specs, ([method, name, description, unit, valueType]) => meter[method](name, { description, unit, valueType }));
        const observables = Record.values(instruments);
        const previous = MutableRef.make(Option.none<Sample>());
        const callback = (result: BatchObservableResult) =>
            Effect.runPromiseWith(context)(
                Effect.map(sample(counters), (current) => {
                    observe(current, MutableRef.getAndSet(previous, Option.some(current))).forEach(([instrument, value, attributes]) => {
                        result.observe(instruments[instrument], value, attributes);
                    });
                }),
                { signal },
            );
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                meter.addBatchObservableCallback(callback, observables);
            }),
            () =>
                Effect.sync(() => {
                    meter.removeBatchObservableCallback(callback, observables);
                }),
        );
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const NodeMetrics = {
    layer: ({ collect = SCOPES, meterProvider, monitoringPrecision }: { readonly collect?: readonly (typeof SCOPES)[number][] | undefined; readonly meterProvider?: MeterProvider | undefined; readonly monitoringPrecision?: number | undefined } = {}): Layer.Layer<never> =>
        Layer.mergeAll(
            Layer.empty,
            ...Record.values(
                Struct.pick(
                    {
                        fibers: Metric.enableRuntimeMetricsLayer,
                        ...Record.map(
                            {
                                runtime: Effect.fnUntraced(
                                    function* (provider: MeterProvider) {
                                        const [instrumentation, runtime] = yield* Effect.tryPromise({
                                            try: () => Promise.all([import('@opentelemetry/instrumentation'), import('@opentelemetry/instrumentation-runtime-node')]),
                                            catch: (cause) => new Cause.UnknownError(cause, 'Node runtime metrics instrumentation unavailable'),
                                        });
                                        yield* Effect.acquireRelease(
                                            Effect.sync(() =>
                                                instrumentation.registerInstrumentations({ instrumentations: [new runtime.RuntimeNodeInstrumentation({ enabled: false, ...Option.fromUndefinedOr(monitoringPrecision).pipe(Option.bindTo('monitoringPrecision'), Option.getOrUndefined) })], meterProvider: provider }),
                                            ),
                                            (unregister) => Effect.sync(unregister),
                                        );
                                    },
                                    Effect.catch((error) => Effect.logWarning('Node runtime metrics instrumentation unavailable', Cause.fail(error))),
                                ),
                                process: collector({
                                    specs: {
                                        cpuTime: ['createObservableCounter', METRIC_PROCESS_CPU_TIME, 'Total CPU seconds broken down by CPU mode', 's', ValueType.DOUBLE],
                                        cpuUtilization: ['createObservableGauge', METRIC_PROCESS_CPU_UTILIZATION, 'Difference in process.cpu.time since last measurement divided by elapsed time and CPUs available to process', '1', ValueType.DOUBLE],
                                        memoryUsage: ['createObservableUpDownCounter', METRIC_PROCESS_MEMORY_USAGE, 'Physical memory in use', 'By', ValueType.INT],
                                        memoryVirtual: ['createObservableUpDownCounter', METRIC_PROCESS_MEMORY_VIRTUAL, 'Committed virtual memory', 'By', ValueType.INT],
                                        pagingFaults: ['createObservableCounter', METRIC_PROCESS_PAGING_FAULTS, 'Page faults made by process', '{fault}', ValueType.INT],
                                        contextSwitches: ['createObservableCounter', METRIC_PROCESS_CONTEXT_SWITCHES, 'Context switches of process', '{context_switch}', ValueType.INT],
                                        diskIo: ['createObservableCounter', METRIC_PROCESS_DISK_IO, 'Disk bytes transferred', 'By', ValueType.INT],
                                        threadCount: ['createObservableUpDownCounter', METRIC_PROCESS_THREAD_COUNT, 'Process threads count', '{thread}', ValueType.INT],
                                        fileDescriptors: ['createObservableUpDownCounter', METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, 'UNIX file descriptors in use by process', '{file_descriptor}', ValueType.INT],
                                        uptime: ['createObservableGauge', METRIC_PROCESS_UPTIME, 'Process uptime in seconds', 's', ValueType.DOUBLE],
                                    },
                                    sample: (counters) =>
                                        Effect.all({
                                            at: Clock.monotonicTimeNanos,
                                            cpu: Effect.sync(() => process.cpuUsage()),
                                            usage: Effect.sync(() => process.resourceUsage()),
                                            rss: Effect.sync(() => process.memoryUsage.rss()),
                                            seconds: Effect.sync(() => process.uptime()),
                                            parallelism: Effect.sync(availableParallelism),
                                            counters: probe('process', Option.flatMapNullishOr(counters, Struct.get('process'))),
                                        }),
                                    observe: ({ at, cpu, usage, rss, seconds, parallelism, counters }, previous) => {
                                        const elapsed = previous.pipe(
                                            Option.filter((prior) => at > prior.at),
                                            Option.map((prior) => ({ cpu: prior.cpu, seconds: Duration.toSeconds(Duration.nanos(at - prior.at)) })),
                                        );
                                        return [
                                            ...Record.toEntries({ user: CPU_MODE_VALUE_USER, system: CPU_MODE_VALUE_SYSTEM }).flatMap(([field, mode]) => [
                                                Tuple.make('cpuTime', Duration.toSeconds({ microseconds: cpu[field] }), { [ATTR_CPU_MODE]: mode }),
                                                ...Option.toArray(elapsed).map((prior) => Tuple.make('cpuUtilization', Duration.toSeconds({ microseconds: Math.max(0, cpu[field] - prior.cpu[field]) }) / prior.seconds / parallelism, { [ATTR_CPU_MODE]: mode })),
                                            ]),
                                            Tuple.make('memoryUsage', rss),
                                            Tuple.make('uptime', seconds),
                                            ...Record.collect({ minorPageFault: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR, majorPageFault: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR }, (field, type) => Tuple.make('pagingFaults', usage[field], { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: type })),
                                            ...Record.collect({ voluntaryContextSwitches: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY, involuntaryContextSwitches: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY }, (field, type) => Tuple.make('contextSwitches', usage[field], { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: type })),
                                            ...Option.toArray(counters).flatMap(({ threads, virtual, descriptors, disk }) => [
                                                ...Array.fromNullishOr(threads).map((count) => Tuple.make('threadCount', count)),
                                                ...Array.fromNullishOr(virtual).map((bytes) => Tuple.make('memoryVirtual', ByteSize.toUnit(bytes, 'B'))),
                                                ...Array.fromNullishOr(descriptors).map((count) => Tuple.make('fileDescriptors', count)),
                                                ...Array.fromNullishOr(disk).flatMap((io) => Record.collect(io, (direction, bytes) => Tuple.make('diskIo', ByteSize.toUnit(bytes, 'B'), { [ATTR_DISK_IO_DIRECTION]: direction }))),
                                            ]),
                                        ];
                                    },
                                }),
                                system: collector({
                                    specs: {
                                        cpuTime: ['createObservableCounter', METRIC_SYSTEM_CPU_TIME, 'Seconds each logical CPU spent on each mode', 's', ValueType.DOUBLE],
                                        cpuUtilization: ['createObservableGauge', METRIC_SYSTEM_CPU_UTILIZATION, 'Change in cumulative CPU time over measurement interval divided by elapsed time per logical CPU', '1', ValueType.DOUBLE],
                                        memoryLimit: ['createObservableUpDownCounter', METRIC_SYSTEM_MEMORY_LIMIT, 'Total virtual memory available in system', 'By', ValueType.INT],
                                        memoryUsage: ['createObservableUpDownCounter', METRIC_SYSTEM_MEMORY_USAGE, 'Memory usage by state', 'By', ValueType.INT],
                                        memoryUtilization: ['createObservableGauge', METRIC_SYSTEM_MEMORY_UTILIZATION, 'Fraction of memory bytes by state', '1', ValueType.DOUBLE],
                                        pagingFaults: ['createObservableCounter', METRIC_SYSTEM_PAGING_FAULTS, 'System page faults', '{fault}', ValueType.INT],
                                        pagingOperations: ['createObservableCounter', METRIC_SYSTEM_PAGING_OPERATIONS, 'System paging operations', '{operation}', ValueType.INT],
                                        networkIo: ['createObservableCounter', METRIC_SYSTEM_NETWORK_IO, 'Network bytes transmitted and received', 'By', ValueType.INT],
                                        networkPackets: ['createObservableCounter', METRIC_SYSTEM_NETWORK_PACKET_COUNT, 'Network packets transferred', '{packet}', ValueType.INT],
                                        networkErrors: ['createObservableCounter', METRIC_SYSTEM_NETWORK_ERRORS, 'Count of network errors detected', '{error}', ValueType.INT],
                                        networkDropped: ['createObservableCounter', METRIC_SYSTEM_NETWORK_PACKET_DROPPED, 'Count of packets dropped or discarded with no error', '{packet}', ValueType.INT],
                                        uptime: ['createObservableGauge', METRIC_SYSTEM_UPTIME, 'System uptime in seconds', 's', ValueType.DOUBLE],
                                    },
                                    sample: (counters) =>
                                        Effect.all(
                                            {
                                                processors: Effect.sync(cpus),
                                                limit: Effect.sync(totalmem),
                                                free: Effect.sync(freemem),
                                                seconds: Effect.sync(uptime),
                                                memory: probe('memory', Option.flatMapNullishOr(counters, Struct.get('memory'))),
                                                interfaces: probe('interfaces', Option.flatMapNullishOr(counters, Struct.get('interfaces'))),
                                            },
                                            { concurrency: 'unbounded' },
                                        ),
                                    observe: ({ processors, limit, free, seconds, memory, interfaces }, previous) => {
                                        const used = Math.min(
                                            limit,
                                            memory.pipe(
                                                Option.flatMapNullishOr(Struct.get('used')),
                                                Option.map(ByteSize.toUnit('B')),
                                                Option.getOrElse(() => Math.max(0, limit - free)),
                                            ),
                                        );
                                        const capacity = Option.liftPredicate(limit, (total) => total > 0);
                                        return [
                                            ...processors.flatMap(({ times }, index) => {
                                                const shares = previous.pipe(
                                                    Option.flatMapNullishOr((prior) => prior.processors[index]?.times),
                                                    Option.map((prior) => Record.map(times, (value, field) => Math.max(0, value - prior[field]))),
                                                    Option.map((deltas) => ({ deltas, total: Math.sumPrecise(Record.values(deltas)) })),
                                                    Option.filter(({ total }) => total > 0),
                                                );
                                                return Record.toEntries({ user: CPU_MODE_VALUE_USER, nice: CPU_MODE_VALUE_NICE, sys: CPU_MODE_VALUE_SYSTEM, idle: CPU_MODE_VALUE_IDLE, irq: CPU_MODE_VALUE_INTERRUPT }).flatMap(([field, mode]) => {
                                                    const attributes = { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: index };
                                                    return [Tuple.make('cpuTime', Duration.toSeconds(Duration.millis(times[field])), attributes), ...Option.toArray(shares).map(({ deltas, total }) => Tuple.make('cpuUtilization', deltas[field] / total, attributes))];
                                                });
                                            }),
                                            Tuple.make('memoryLimit', limit),
                                            Tuple.make('uptime', seconds),
                                            ...Record.toEntries({ [SYSTEM_MEMORY_STATE_VALUE_USED]: used, [SYSTEM_MEMORY_STATE_VALUE_AVAILABLE]: limit - used }).flatMap(([state, bytes]) => [
                                                Tuple.make('memoryUsage', bytes, { [ATTR_SYSTEM_MEMORY_STATE]: state }),
                                                ...Option.toArray(capacity).map((total) => Tuple.make('memoryUtilization', bytes / total, { [ATTR_SYSTEM_MEMORY_STATE]: state })),
                                            ]),
                                            ...memory
                                                .pipe(Option.flatMapNullishOr(Struct.get('paging')), Option.toArray)
                                                .flatMap((paging) => [
                                                    Tuple.make('pagingFaults', paging.faults),
                                                    ...Record.collect(
                                                        {
                                                            pageins: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR },
                                                            pageouts: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR },
                                                            swapins: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR },
                                                            swapouts: { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR },
                                                        },
                                                        (field, attributes) => Tuple.make('pagingOperations', paging[field], attributes),
                                                    ),
                                                ]),
                                            ...Option.getOrElse(interfaces, Array.empty).flatMap(({ name, traffic }) =>
                                                Record.collect(traffic, (direction, counters) => {
                                                    const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: name, [ATTR_NETWORK_IO_DIRECTION]: direction };
                                                    return [Tuple.make('networkIo', ByteSize.toUnit(counters.bytes, 'B'), attributes), Tuple.make('networkPackets', counters.packets, attributes), Tuple.make('networkErrors', counters.errors, attributes), Tuple.make('networkDropped', counters.dropped, attributes)];
                                                }).flat(),
                                            ),
                                        ];
                                    },
                                }),
                            },
                            (start) => Effect.sync(() => meterProvider ?? metrics.getMeterProvider()).pipe(Effect.flatMap(start), Layer.effectDiscard),
                        ),
                    },
                    collect,
                ),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeMetrics };
