import { availableParallelism, type CpuInfo, cpus, freemem, totalmem, uptime } from 'node:os';
import process from 'node:process';
import { ERROR_TYPE_VALUE_OTHER } from '@opentelemetry/semantic-conventions';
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
    METRIC_PROCESS_DISK_OPERATIONS,
    METRIC_PROCESS_MEMORY_USAGE,
    METRIC_PROCESS_MEMORY_UTILIZATION,
    METRIC_PROCESS_MEMORY_VIRTUAL,
    METRIC_PROCESS_PAGING_FAULTS,
    METRIC_PROCESS_THREAD_COUNT,
    METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT,
    METRIC_PROCESS_UPTIME,
    METRIC_SYSTEM_CPU_FREQUENCY,
    METRIC_SYSTEM_CPU_LOGICAL_COUNT,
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
import { Array, ByteSize, Cause, Clock, Duration, Effect, Function, Layer, MutableRef, Number, Option, type PlatformError, Record, Schema, Struct, UndefinedOr } from 'effect';
import type { OtlpMetrics } from 'effect/observability';
import { OsCounters } from '#/collectors/os-counters';
import { Sampling } from '#/collectors/sampling';
import { Instrument } from '#/measurement/instrument';
import { Unit } from '#/measurement/unit';

// --- [TYPES] ---------------------------------------------------------------------------

interface InterfaceTraffic {
    readonly bytes: ByteSize.ByteSize;
    readonly packets: bigint;
    readonly errors: bigint;
    readonly dropped: bigint;
}

interface SystemSample {
    readonly cpuCount: bigint;
    readonly cpus: readonly { readonly frequency: number; readonly time: Record.ReadonlyRecord<keyof CpuInfo['times'], number>; readonly utilization: Record.ReadonlyRecord<keyof CpuInfo['times'], number> }[];
    readonly memoryLimit: ByteSize.ByteSize;
    readonly memoryUsed: bigint;
    readonly memoryAvailable: bigint;
    readonly memoryUtilizationUsed: number;
    readonly memoryUtilizationAvailable: number;
    readonly paging: { readonly faults: bigint; readonly pageins: bigint; readonly pageouts: bigint; readonly swapins: bigint; readonly swapouts: bigint };
    readonly uptime: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SCOPES = ['process', 'system'] as const;
const DEFAULT_MAX_INTERFACES = 256;
const LOGICAL_CPU_COUNT = Number.max(1, cpus().length);
const SYSTEM_CPU_MODES = { user: CPU_MODE_VALUE_USER, nice: CPU_MODE_VALUE_NICE, sys: CPU_MODE_VALUE_SYSTEM, idle: CPU_MODE_VALUE_IDLE, irq: CPU_MODE_VALUE_INTERRUPT } as const;
const NETWORK_DIRECTIONS = [NETWORK_IO_DIRECTION_VALUE_RECEIVE, NETWORK_IO_DIRECTION_VALUE_TRANSMIT] as const;
const ZERO_PAGING = { faults: 0n, pageins: 0n, pageouts: 0n, swapins: 0n, swapouts: 0n } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ProcessCpuAttributes = Schema.Struct({ [ATTR_CPU_MODE]: Schema.Literals([CPU_MODE_VALUE_USER, CPU_MODE_VALUE_SYSTEM]) });
const PagingFaultType = Schema.Literals([SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR, SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR]);
const DiskIoAttributes = Schema.Struct({ [ATTR_DISK_IO_DIRECTION]: Schema.Literals([DISK_IO_DIRECTION_VALUE_READ, DISK_IO_DIRECTION_VALUE_WRITE]) });
const SystemCpuMode = Schema.Literals([CPU_MODE_VALUE_USER, CPU_MODE_VALUE_NICE, CPU_MODE_VALUE_SYSTEM, CPU_MODE_VALUE_IDLE, CPU_MODE_VALUE_INTERRUPT]);
const MemoryStateAttributes = Schema.Struct({ [ATTR_SYSTEM_MEMORY_STATE]: Schema.Literals([SYSTEM_MEMORY_STATE_VALUE_USED, SYSTEM_MEMORY_STATE_VALUE_AVAILABLE]) });
const NetworkDirection = Schema.Literals(NETWORK_DIRECTIONS);

const makeCpuInstruments = (max: number) => {
    const logicalCpuNumber = Instrument.capped(Schema.Natural, { max });
    const systemCpuAttributes = Schema.Struct({ [ATTR_CPU_MODE]: SystemCpuMode, [ATTR_CPU_LOGICAL_NUMBER]: logicalCpuNumber });
    return {
        systemCpuFrequency: Instrument.gauge({ name: METRIC_SYSTEM_CPU_FREQUENCY, description: 'Operating frequency of the logical CPU in Hertz', unit: 'Hz', attributes: Schema.Struct({ [ATTR_CPU_LOGICAL_NUMBER]: logicalCpuNumber }) }),
        systemCpuTime: Instrument.counter({ name: METRIC_SYSTEM_CPU_TIME, description: 'Seconds each logical CPU spent on each mode', unit: 's', attributes: systemCpuAttributes }),
        systemCpuUtilization: Instrument.gauge({ name: METRIC_SYSTEM_CPU_UTILIZATION, description: 'Change in cumulative CPU time over measurement interval divided by elapsed time per logical CPU', unit: '1', attributes: systemCpuAttributes }),
    };
};

const makeNetworkInstruments = (max: number) => {
    const networkAttributes = Schema.Struct({ [ATTR_NETWORK_INTERFACE_NAME]: Instrument.capped(Schema.NonEmptyString, { max }), [ATTR_NETWORK_IO_DIRECTION]: NetworkDirection });
    return {
        systemNetworkIo: Instrument.counter({ name: METRIC_SYSTEM_NETWORK_IO, description: 'Network bytes transmitted and received', unit: 'By', bigint: true, attributes: networkAttributes }),
        systemNetworkPacketCount: Instrument.counter({ name: METRIC_SYSTEM_NETWORK_PACKET_COUNT, description: 'Network packets transferred', unit: Unit.count('packet'), bigint: true, attributes: networkAttributes }),
        systemNetworkErrors: Instrument.counter({ name: METRIC_SYSTEM_NETWORK_ERRORS, description: 'Count of network errors detected', unit: Unit.count('error'), bigint: true, attributes: networkAttributes }),
        systemNetworkPacketDropped: Instrument.counter({ name: METRIC_SYSTEM_NETWORK_PACKET_DROPPED, description: 'Count of packets dropped or discarded with no error', unit: Unit.count('packet'), bigint: true, attributes: networkAttributes }),
    };
};

const instruments = {
    processCpuTime: Instrument.counter({ name: METRIC_PROCESS_CPU_TIME, description: 'Total CPU seconds broken down by different CPU modes', unit: 's', attributes: ProcessCpuAttributes }),
    processCpuUtilization: Instrument.gauge({ name: METRIC_PROCESS_CPU_UTILIZATION, description: 'Difference in process.cpu.time since the last measurement divided by elapsed time and CPUs available to the process', unit: '1', attributes: ProcessCpuAttributes }),
    processMemoryUsage: Instrument.upDownCounter({ name: METRIC_PROCESS_MEMORY_USAGE, description: 'Physical memory in use', unit: 'By', bigint: true }),
    processMemoryUtilization: Instrument.gauge({ name: METRIC_PROCESS_MEMORY_UTILIZATION, description: 'Fraction of total physical memory used by the process', unit: '1' }),
    processMemoryVirtual: Instrument.upDownCounter({ name: METRIC_PROCESS_MEMORY_VIRTUAL, description: 'Committed virtual memory', unit: 'By', bigint: true }),
    processPagingFaults: Instrument.counter({ name: METRIC_PROCESS_PAGING_FAULTS, description: 'Page faults made by the process', unit: Unit.count('fault'), bigint: true, attributes: Schema.Struct({ [ATTR_SYSTEM_PAGING_FAULT_TYPE]: PagingFaultType }) }),
    processContextSwitches: Instrument.counter({
        name: METRIC_PROCESS_CONTEXT_SWITCHES,
        description: 'Context switches of the process',
        unit: Unit.count('context_switch'),
        bigint: true,
        attributes: Schema.Struct({ [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: Schema.Literals([PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY, PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY]) }),
    }),
    processDiskIo: Instrument.counter({ name: METRIC_PROCESS_DISK_IO, description: 'Disk bytes transferred by the process', unit: 'By', bigint: true, attributes: DiskIoAttributes }),
    processDiskOperations: Instrument.counter({ name: METRIC_PROCESS_DISK_OPERATIONS, description: 'Disk operations performed by the process', unit: Unit.count('operation'), bigint: true, attributes: DiskIoAttributes }),
    processThreadCount: Instrument.upDownCounter({ name: METRIC_PROCESS_THREAD_COUNT, description: 'Process threads count', unit: Unit.count('thread'), bigint: true }),
    processUnixFileDescriptorCount: Instrument.upDownCounter({ name: METRIC_PROCESS_UNIX_FILE_DESCRIPTOR_COUNT, description: 'UNIX file descriptors in use by the process', unit: Unit.count('file_descriptor'), bigint: true }),
    processUptime: Instrument.gauge({ name: METRIC_PROCESS_UPTIME, description: 'Process uptime in seconds', unit: 's' }),
    systemCpuLogicalCount: Instrument.upDownCounter({ name: METRIC_SYSTEM_CPU_LOGICAL_COUNT, description: 'Number of logical processor cores', unit: Unit.count('cpu'), bigint: true }),
    ...makeCpuInstruments(LOGICAL_CPU_COUNT),
    systemMemoryLimit: Instrument.upDownCounter({ name: METRIC_SYSTEM_MEMORY_LIMIT, description: 'Total virtual memory available in the system', unit: 'By', bigint: true }),
    systemMemoryUsage: Instrument.upDownCounter({ name: METRIC_SYSTEM_MEMORY_USAGE, description: 'Memory usage by state', unit: 'By', bigint: true, attributes: MemoryStateAttributes }),
    systemMemoryUtilization: Instrument.gauge({ name: METRIC_SYSTEM_MEMORY_UTILIZATION, description: 'Fraction of memory bytes by state', unit: '1', attributes: MemoryStateAttributes }),
    systemPagingFaults: Instrument.counter({ name: METRIC_SYSTEM_PAGING_FAULTS, description: 'System page faults', unit: Unit.count('fault'), bigint: true }),
    systemPagingOperations: Instrument.counter({
        name: METRIC_SYSTEM_PAGING_OPERATIONS,
        description: 'System paging operations',
        unit: Unit.count('operation'),
        bigint: true,
        attributes: Schema.Struct({ [ATTR_SYSTEM_PAGING_DIRECTION]: Schema.Literals([SYSTEM_PAGING_DIRECTION_VALUE_IN, SYSTEM_PAGING_DIRECTION_VALUE_OUT]), [ATTR_SYSTEM_PAGING_FAULT_TYPE]: PagingFaultType }),
    }),
    ...makeNetworkInstruments(DEFAULT_MAX_INTERFACES),
    systemUptime: Instrument.gauge({ name: METRIC_SYSTEM_UPTIME, description: 'System uptime in seconds', unit: 's' }),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const deltaByteSize = (useBaseline: boolean, current: ByteSize.ByteSize, baseline: ByteSize.ByteSize): ByteSize.ByteSize => (useBaseline ? Option.getOrElse(ByteSize.subtract(current, baseline), () => ByteSize.zero) : current);

const countDelta = (useBaseline: boolean, current: bigint, prior: bigint | undefined): bigint => UndefinedOr.match(prior, { onUndefined: () => (useBaseline ? 0n : current), onDefined: (prev) => (current >= prev ? current - prev : current) });

const logProbeFailure = (probe: 'process' | 'memory' | 'interfaces') => (error: PlatformError.PlatformError) => Effect.logWarning('OS counter probe failed', Cause.fail(error)).pipe(Effect.annotateLogs({ probe }));

const attachProcess = Effect.fnUntraced(function* (counters: Option.Option<OsCounters['Service']>, pollInterval: Duration.Input, useBaseline: boolean) {
    const clock = yield* Clock.Clock;
    const initialCpu = process.cpuUsage();
    const initialUsage = process.resourceUsage();
    const previous = MutableRef.make(Option.none<{ readonly at: bigint; readonly cpu: NodeJS.CpuUsage }>());
    yield* Sampling.batch({
        sample: () => {
            const at = clock.monotonicTimeNanosUnsafe();
            const cpu = process.cpuUsage();
            const usage = process.resourceUsage();
            const rss = process.memoryUsage.rss();
            const total = totalmem();
            const parallelism = Number.max(1, availableParallelism());
            const prior = MutableRef.getAndSet(previous, Option.some({ at, cpu }));
            const elapsedSec = Option.match(prior, { onNone: () => 0, onSome: (prev) => (at > prev.at ? Duration.toSeconds(Duration.nanos(at - prev.at)) : 0) });
            const cpuUtilization = (field: keyof NodeJS.CpuUsage): number =>
                Option.match(prior, { onNone: () => 0, onSome: (prev) => (elapsedSec > 0 ? Unit.convert(Number.max(0, cpu[field] - prev.cpu[field]), 'us', 's') / elapsedSec / parallelism : 0) });
            return {
                cpuTime: { user: Unit.convert(Sampling.fromBaselineNumber(useBaseline, cpu.user, initialCpu.user), 'us', 's'), system: Unit.convert(Sampling.fromBaselineNumber(useBaseline, cpu.system, initialCpu.system), 'us', 's') },
                cpuUtilization: { user: cpuUtilization('user'), system: cpuUtilization('system') },
                memoryUsage: ByteSize.bytes(rss),
                memoryUtilization: total > 0 ? rss / total : 0,
                pagingFaults: { minor: Sampling.fromBaselineBigInt(useBaseline, BigInt(usage.minorPageFault), BigInt(initialUsage.minorPageFault)), major: Sampling.fromBaselineBigInt(useBaseline, BigInt(usage.majorPageFault), BigInt(initialUsage.majorPageFault)) },
                contextSwitches: {
                    voluntary: Sampling.fromBaselineBigInt(useBaseline, BigInt(usage.voluntaryContextSwitches), BigInt(initialUsage.voluntaryContextSwitches)),
                    involuntary: Sampling.fromBaselineBigInt(useBaseline, BigInt(usage.involuntaryContextSwitches), BigInt(initialUsage.involuntaryContextSwitches)),
                },
                diskOperations: { read: Sampling.fromBaselineBigInt(useBaseline, BigInt(usage.fsRead), BigInt(initialUsage.fsRead)), write: Sampling.fromBaselineBigInt(useBaseline, BigInt(usage.fsWrite), BigInt(initialUsage.fsWrite)) },
                uptime: process.uptime(),
            };
        },
        metrics: [
            Sampling.bind(instruments.processCpuTime, ({ cpuTime }) => cpuTime.user, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_USER }),
            Sampling.bind(instruments.processCpuTime, ({ cpuTime }) => cpuTime.system, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_SYSTEM }),
            Sampling.bind(instruments.processCpuUtilization, ({ cpuUtilization }) => cpuUtilization.user, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_USER }),
            Sampling.bind(instruments.processCpuUtilization, ({ cpuUtilization }) => cpuUtilization.system, { [ATTR_CPU_MODE]: CPU_MODE_VALUE_SYSTEM }),
            Sampling.bind(instruments.processMemoryUsage, ({ memoryUsage }) => memoryUsage),
            Sampling.bind(instruments.processMemoryUtilization, ({ memoryUtilization }) => memoryUtilization),
            Sampling.bind(instruments.processPagingFaults, ({ pagingFaults }) => pagingFaults.minor, { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR }),
            Sampling.bind(instruments.processPagingFaults, ({ pagingFaults }) => pagingFaults.major, { [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR }),
            Sampling.bind(instruments.processContextSwitches, ({ contextSwitches }) => contextSwitches.voluntary, { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_VOLUNTARY }),
            Sampling.bind(instruments.processContextSwitches, ({ contextSwitches }) => contextSwitches.involuntary, { [ATTR_PROCESS_CONTEXT_SWITCH_TYPE]: PROCESS_CONTEXT_SWITCH_TYPE_VALUE_INVOLUNTARY }),
            Sampling.bind(instruments.processDiskOperations, ({ diskOperations }) => diskOperations.read, { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_READ }),
            Sampling.bind(instruments.processDiskOperations, ({ diskOperations }) => diskOperations.write, { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_WRITE }),
            Sampling.bind(instruments.processUptime, (sample) => sample.uptime),
        ],
    });
    yield* Option.flatMapNullishOr(counters, Struct.get('process')).pipe(
        Option.match({
            onNone: () => Effect.void,
            onSome: Effect.fnUntraced(function* (readProcess) {
                const latest = MutableRef.make(Option.none<Effect.Success<typeof readProcess>>());
                yield* Sampling.poll({
                    interval: pollInterval,
                    sample: readProcess,
                    apply: (snapshot) =>
                        Effect.sync(() => {
                            MutableRef.set(latest, Option.some(snapshot));
                        }),
                    onError: logProbeFailure('process'),
                });
                yield* MutableRef.get(latest).pipe(
                    Option.match({
                        onNone: () => Effect.void,
                        onSome: (initial) => {
                            const bindings = [
                                ...Array.fromNullishOr(initial.virtual).map(() => Sampling.bind(instruments.processMemoryVirtual, (snapshot: typeof initial) => snapshot.virtual ?? ByteSize.zero)),
                                ...Array.fromNullishOr(initial.disk).flatMap((baselineDisk) => [
                                    Sampling.bind(instruments.processDiskIo, (snapshot: typeof initial) => deltaByteSize(useBaseline, snapshot.disk?.[DISK_IO_DIRECTION_VALUE_READ] ?? ByteSize.zero, baselineDisk[DISK_IO_DIRECTION_VALUE_READ]), { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_READ }),
                                    Sampling.bind(instruments.processDiskIo, (snapshot: typeof initial) => deltaByteSize(useBaseline, snapshot.disk?.[DISK_IO_DIRECTION_VALUE_WRITE] ?? ByteSize.zero, baselineDisk[DISK_IO_DIRECTION_VALUE_WRITE]), { [ATTR_DISK_IO_DIRECTION]: DISK_IO_DIRECTION_VALUE_WRITE }),
                                ]),
                                ...Array.fromNullishOr(initial.threads).map(() => Sampling.bind(instruments.processThreadCount, (snapshot: typeof initial) => BigInt(snapshot.threads ?? 0))),
                                ...Array.fromNullishOr(initial.descriptors).map(() => Sampling.bind(instruments.processUnixFileDescriptorCount, (snapshot: typeof initial) => BigInt(snapshot.descriptors ?? 0))),
                            ];
                            return bindings.length === 0 ? Effect.void : Sampling.batch({ sample: () => Option.getOrElse(MutableRef.get(latest), () => initial), metrics: bindings });
                        },
                    }),
                );
            }),
        }),
    );
});

const attachSystem = Effect.fnUntraced(function* (counters: Option.Option<OsCounters['Service']>, pollInterval: Duration.Input, maxInterfaces: number, useBaseline: boolean) {
    const latestMemory = MutableRef.make(Option.none<Effect.Success<NonNullable<OsCounters['Service']['memory']>>>());
    yield* Option.flatMapNullishOr(counters, Struct.get('memory')).pipe(
        Option.match({
            onNone: () => Effect.void,
            onSome: (readMemory) =>
                Sampling.poll({
                    interval: pollInterval,
                    sample: readMemory,
                    apply: (snapshot) =>
                        Effect.sync(() => {
                            MutableRef.set(latestMemory, Option.some(snapshot));
                        }),
                    onError: logProbeFailure('memory'),
                }),
        }),
    );
    const initialPaging = Option.flatMapNullishOr(MutableRef.get(latestMemory), Struct.get('paging'));
    const initialProcessors = cpus();
    const cpuInstruments = initialProcessors.length > LOGICAL_CPU_COUNT ? makeCpuInstruments(initialProcessors.length) : { systemCpuFrequency: instruments.systemCpuFrequency, systemCpuTime: instruments.systemCpuTime, systemCpuUtilization: instruments.systemCpuUtilization };
    const previousProcessors = MutableRef.make(Option.none<readonly CpuInfo[]>());
    yield* Sampling.batch({
        sample: (): SystemSample => {
            const processors = cpus();
            const priorProcessors = MutableRef.getAndSet(previousProcessors, Option.some(processors));
            const cpuSnapshots = processors.map(({ speed, times }, index) => {
                const initialTimes = initialProcessors[index]?.times;
                const priorTimes = Option.flatMapNullishOr(priorProcessors, (prior) => prior[index]?.times);
                const shares = Option.map(priorTimes, (prior) => {
                    const deltas = Record.map(times, (value, field) => Number.max(0, value - prior[field]));
                    return { deltas, total: Math.sumPrecise(Record.values(deltas)) };
                });
                return {
                    frequency: Unit.convert(speed, 'MHz', 'Hz'),
                    time: Record.map(times, (value, field) => Unit.convert(Sampling.fromBaselineNumber(useBaseline, value, initialTimes?.[field] ?? 0), 'ms', 's')),
                    utilization: Record.map(times, (_, field) => Option.match(shares, { onNone: () => 0, onSome: ({ deltas, total }) => (total > 0 ? deltas[field] / total : 0) })),
                };
            });
            const limit = totalmem();
            const memory = MutableRef.get(latestMemory);
            const used = Option.flatMapNullishOr(memory, Struct.get('used')).pipe(
                Option.map((bytes) => Number.clamp(ByteSize.toUnit(bytes, 'B'), { minimum: 0, maximum: limit })),
                Option.orElse(() =>
                    Option.flatMapNullishOr(memory, Struct.get('available')).pipe(Option.map((bytes) => Number.clamp(limit - Number.clamp(ByteSize.toUnit(bytes, 'B'), { minimum: 0, maximum: limit }), { minimum: 0, maximum: limit }))),
                ),
                Option.getOrElse(() => Number.clamp(limit - Number.clamp(freemem(), { minimum: 0, maximum: limit }), { minimum: 0, maximum: limit })),
            );
            const available = Number.clamp(limit - used, { minimum: 0, maximum: limit });
            const currentPaging = Option.flatMapNullishOr(memory, Struct.get('paging'));
            const paging = Option.all([currentPaging, initialPaging]).pipe(
                Option.match({
                    onNone: () => ZERO_PAGING,
                    onSome: ([current, base]) => ({
                        faults: Sampling.fromBaselineBigInt(useBaseline, BigInt(current.faults), BigInt(base.faults)),
                        pageins: Sampling.fromBaselineBigInt(useBaseline, BigInt(current.pageins), BigInt(base.pageins)),
                        pageouts: Sampling.fromBaselineBigInt(useBaseline, BigInt(current.pageouts), BigInt(base.pageouts)),
                        swapins: Sampling.fromBaselineBigInt(useBaseline, BigInt(current.swapins), BigInt(base.swapins)),
                        swapouts: Sampling.fromBaselineBigInt(useBaseline, BigInt(current.swapouts), BigInt(base.swapouts)),
                    }),
                }),
            );
            return {
                cpuCount: BigInt(processors.length),
                cpus: cpuSnapshots,
                memoryLimit: ByteSize.bytes(limit),
                memoryUsed: BigInt(Math.round(used)),
                memoryAvailable: BigInt(Math.round(available)),
                memoryUtilizationUsed: limit > 0 ? used / limit : 0,
                memoryUtilizationAvailable: limit > 0 ? available / limit : 0,
                paging,
                uptime: uptime(),
            };
        },
        metrics: [
            Sampling.bind(instruments.systemCpuLogicalCount, (sample: SystemSample) => sample.cpuCount),
            ...initialProcessors.flatMap((cpu, index) => [
                ...(cpu.speed > 0 ? [Sampling.bind(cpuInstruments.systemCpuFrequency, (sample: SystemSample) => sample.cpus[index]?.frequency ?? 0, { [ATTR_CPU_LOGICAL_NUMBER]: index })] : []),
                ...Record.toEntries(SYSTEM_CPU_MODES).flatMap(([field, mode]) => [
                    Sampling.bind(cpuInstruments.systemCpuTime, (sample: SystemSample) => sample.cpus[index]?.time[field] ?? 0, { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: index }),
                    Sampling.bind(cpuInstruments.systemCpuUtilization, (sample: SystemSample) => sample.cpus[index]?.utilization[field] ?? 0, { [ATTR_CPU_MODE]: mode, [ATTR_CPU_LOGICAL_NUMBER]: index }),
                ]),
            ]),
            Sampling.bind(instruments.systemMemoryLimit, (sample: SystemSample) => sample.memoryLimit),
            Sampling.bind(instruments.systemMemoryUsage, (sample: SystemSample) => sample.memoryUsed, { [ATTR_SYSTEM_MEMORY_STATE]: SYSTEM_MEMORY_STATE_VALUE_USED }),
            Sampling.bind(instruments.systemMemoryUsage, (sample: SystemSample) => sample.memoryAvailable, { [ATTR_SYSTEM_MEMORY_STATE]: SYSTEM_MEMORY_STATE_VALUE_AVAILABLE }),
            Sampling.bind(instruments.systemMemoryUtilization, (sample: SystemSample) => sample.memoryUtilizationUsed, { [ATTR_SYSTEM_MEMORY_STATE]: SYSTEM_MEMORY_STATE_VALUE_USED }),
            Sampling.bind(instruments.systemMemoryUtilization, (sample: SystemSample) => sample.memoryUtilizationAvailable, { [ATTR_SYSTEM_MEMORY_STATE]: SYSTEM_MEMORY_STATE_VALUE_AVAILABLE }),
            ...(Option.isSome(initialPaging)
                ? [
                      Sampling.bind(instruments.systemPagingFaults, (sample: SystemSample) => sample.paging.faults),
                      Sampling.bind(instruments.systemPagingOperations, (sample: SystemSample) => sample.paging.pageins, { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR }),
                      Sampling.bind(instruments.systemPagingOperations, (sample: SystemSample) => sample.paging.pageouts, { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MINOR }),
                      Sampling.bind(instruments.systemPagingOperations, (sample: SystemSample) => sample.paging.swapins, { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_IN, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR }),
                      Sampling.bind(instruments.systemPagingOperations, (sample: SystemSample) => sample.paging.swapouts, { [ATTR_SYSTEM_PAGING_DIRECTION]: SYSTEM_PAGING_DIRECTION_VALUE_OUT, [ATTR_SYSTEM_PAGING_FAULT_TYPE]: SYSTEM_PAGING_FAULT_TYPE_VALUE_MAJOR }),
                  ]
                : []),
            Sampling.bind(instruments.systemUptime, (sample: SystemSample) => sample.uptime),
        ],
    });
    yield* Option.flatMapNullishOr(counters, Struct.get('interfaces')).pipe(
        Option.match({
            onNone: () => Effect.void,
            onSome: (readInterfaces) => {
                const networkInstruments =
                    maxInterfaces === DEFAULT_MAX_INTERFACES
                        ? {
                              systemNetworkIo: instruments.systemNetworkIo,
                              systemNetworkPacketCount: instruments.systemNetworkPacketCount,
                              systemNetworkErrors: instruments.systemNetworkErrors,
                              systemNetworkPacketDropped: instruments.systemNetworkPacketDropped,
                          }
                        : makeNetworkInstruments(maxInterfaces);
                const admittedInterfaces = new Set<string>();
                const previousTraffic = new Map<string, Map<typeof NetworkDirection.Type, InterfaceTraffic>>();
                return Sampling.poll({
                    interval: pollInterval,
                    sample: readInterfaces,
                    apply: (entries) => {
                        const currentRawNames = new Set(entries.map(({ name }) => name));
                        previousTraffic
                            .keys()
                            .filter((name) => !currentRawNames.has(name))
                            .toArray()
                            .forEach((name) => {
                                previousTraffic.delete(name);
                            });
                        const aggregated = new Map<string, Map<typeof NetworkDirection.Type, InterfaceTraffic>>();
                        entries.forEach(({ name, traffic }) => {
                            const key = (name === ERROR_TYPE_VALUE_OTHER || admittedInterfaces.has(name) ? name : undefined) ?? (admittedInterfaces.size < maxInterfaces ? Function.SK(admittedInterfaces.add(name), name) : ERROR_TYPE_VALUE_OTHER);
                            const byDirection = previousTraffic.getOrInsertComputed(name, () => new Map());
                            const targetByDirection = aggregated.getOrInsertComputed(key, () => new Map());
                            NETWORK_DIRECTIONS.forEach((direction) => {
                                const reading = traffic[direction];
                                const current: InterfaceTraffic = { bytes: reading.bytes, packets: BigInt(reading.packets), errors: BigInt(reading.errors), dropped: BigInt(reading.dropped) };
                                const prior = byDirection.get(direction);
                                byDirection.set(direction, current);
                                const deltaBytes = UndefinedOr.match(prior, { onUndefined: () => (useBaseline ? ByteSize.zero : current.bytes), onDefined: (prev) => Option.getOrElse(ByteSize.subtract(current.bytes, prev.bytes), () => current.bytes) });
                                const deltaPackets = countDelta(useBaseline, current.packets, prior?.packets);
                                const deltaErrors = countDelta(useBaseline, current.errors, prior?.errors);
                                const deltaDropped = countDelta(useBaseline, current.dropped, prior?.dropped);
                                const existing = targetByDirection.get(direction);
                                targetByDirection.set(
                                    direction,
                                    existing === undefined
                                        ? { bytes: deltaBytes, packets: deltaPackets, errors: deltaErrors, dropped: deltaDropped }
                                        : { bytes: ByteSize.sum(existing.bytes, deltaBytes), packets: existing.packets + deltaPackets, errors: existing.errors + deltaErrors, dropped: existing.dropped + deltaDropped },
                                );
                            });
                        });
                        return Effect.forEach(
                            aggregated.entries().flatMap(([interfaceName, byDirection]) => byDirection.entries().map(([direction, delta]) => ({ interfaceName, direction, delta }))),
                            ({ interfaceName, direction, delta }) => {
                                const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: interfaceName, [ATTR_NETWORK_IO_DIRECTION]: direction };
                                return Effect.all(
                                    [
                                        networkInstruments.systemNetworkIo.add(delta.bytes, attributes),
                                        networkInstruments.systemNetworkPacketCount.add(delta.packets, attributes),
                                        networkInstruments.systemNetworkErrors.add(delta.errors, attributes),
                                        networkInstruments.systemNetworkPacketDropped.add(delta.dropped, attributes),
                                    ],
                                    { discard: true },
                                );
                            },
                            { discard: true },
                        ).pipe(Effect.as(new Set(aggregated.keys())));
                    },
                    cleanup: (departed) => {
                        previousTraffic.delete(departed);
                        return Effect.forEach(
                            NETWORK_DIRECTIONS,
                            (direction) => {
                                const attributes = { [ATTR_NETWORK_INTERFACE_NAME]: departed, [ATTR_NETWORK_IO_DIRECTION]: direction };
                                return Effect.all([networkInstruments.systemNetworkIo.remove(attributes), networkInstruments.systemNetworkPacketCount.remove(attributes), networkInstruments.systemNetworkErrors.remove(attributes), networkInstruments.systemNetworkPacketDropped.remove(attributes)], { discard: true });
                            },
                            { discard: true },
                        );
                    },
                    onError: logProbeFailure('interfaces'),
                });
            },
        }),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HostCollector = {
    instruments,
    layer: (options?: {
        readonly scopes?: readonly ('process' | 'system')[] | undefined;
        readonly pollInterval?: Duration.Input | undefined;
        readonly maxInterfaces?: number | undefined;
        readonly temporality?: OtlpMetrics.AggregationTemporality | undefined;
        readonly baselineDelta?: boolean | undefined;
    }): Layer.Layer<never> =>
        Layer.effectDiscard(
            Effect.gen(function* () {
                const scopes = options?.scopes ?? DEFAULT_SCOPES;
                const useBaseline = options?.baselineDelta ?? options?.temporality === 'delta';
                const counters = yield* OsCounters.resolve(process.platform === 'linux');
                const pollInterval = options?.pollInterval ?? Sampling.DEFAULT_POLL_INTERVAL;
                yield* Array.contains(scopes, 'process') ? attachProcess(counters, pollInterval, useBaseline) : Effect.void;
                yield* Array.contains(scopes, 'system') ? attachSystem(counters, pollInterval, options?.maxInterfaces ?? DEFAULT_MAX_INTERFACES, useBaseline) : Effect.void;
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostCollector };
