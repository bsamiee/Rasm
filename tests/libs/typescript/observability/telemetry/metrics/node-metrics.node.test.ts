import { cpus } from 'node:os';
import process from 'node:process';
import { assert, it } from '@effect/vitest';
import { AggregationTemporality, InMemoryMetricExporter, PeriodicExportingMetricReader } from '@opentelemetry/sdk-metrics';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { ByteSize, Effect, Layer, PlatformError, Record, Struct } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

vi.mock(import('node:os'), async (importOriginal) => ({ ...(await importOriginal()), availableParallelism: () => 4, totalmem: () => 1000, freemem: () => 250, cpus: vi.fn<typeof cpus>(() => []) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const started = Effect.fnUntraced(function* (scope: 'process' | 'system') {
    const reader = new PeriodicExportingMetricReader({ exporter: new InMemoryMetricExporter(AggregationTemporality.CUMULATIVE) });
    yield* Layer.build(NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [], sdk: { spanProcessors: [], logRecordProcessors: [], metricReaders: [reader] }, metrics: { collect: [scope] } }));
    return reader;
});

const collected = Effect.fnUntraced(function* (reader: PeriodicExportingMetricReader) {
    const { errors, resourceMetrics } = yield* Effect.promise(() => reader.collect());
    assert.deepStrictEqual(errors, []);
    return Record.fromIterableWith(
        resourceMetrics.scopeMetrics.flatMap(({ metrics }) => metrics),
        ({ descriptor, dataPoints }) => [descriptor.name, dataPoints.map(({ attributes, value }) => ({ attributes, value }))],
    );
});

const unreadable = Effect.fail(PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString' }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'divides the CPU time of the process by the elapsed time and the CPUs from the second collection on',
    Effect.fnUntraced(function* () {
        const usage = vi.spyOn(process, 'cpuUsage').mockReturnValue({ user: 3_000_000, system: 1_000_000 });
        const reader = yield* started('process');
        const first = yield* collected(reader);
        assert.sameDeepMembers(first['process.cpu.time'] ?? [], [
            { attributes: { 'cpu.mode': 'user' }, value: 3 },
            { attributes: { 'cpu.mode': 'system' }, value: 1 },
        ]);
        assert.notProperty(first, 'process.cpu.utilization');
        usage.mockReturnValue({ user: 3_500_000, system: 1_250_000 });
        yield* TestClock.adjust('2 seconds');
        assert.sameDeepMembers((yield* collected(reader))['process.cpu.utilization'] ?? [], [
            { attributes: { 'cpu.mode': 'user' }, value: 0.0625 },
            { attributes: { 'cpu.mode': 'system' }, value: 0.03125 },
        ]);
    }),
);

it.effect(
    'reports the share of time a logical CPU spent in each mode since the last collection',
    Effect.fnUntraced(function* () {
        vi.mocked(cpus)
            .mockReturnValueOnce([{ model: '', speed: 0, times: { user: 1000, nice: 0, sys: 500, idle: 2500, irq: 0 } }])
            .mockReturnValueOnce([{ model: '', speed: 0, times: { user: 1250, nice: 0, sys: 625, idle: 3125, irq: 0 } }]);
        const reader = yield* started('system');
        assert.notProperty(yield* collected(reader), 'system.cpu.utilization');
        assert.sameDeepMembers(
            (yield* collected(reader))['system.cpu.utilization'] ?? [],
            Record.toEntries({ user: 0.25, nice: 0, system: 0.125, idle: 0.625, interrupt: 0 }).map(([mode, value]) => ({ attributes: { 'cpu.mode': mode, 'cpu.logical_number': 0 }, value })),
        );
    }),
);

it.effect.each([
    { counter: 'below the total', memory: Effect.succeed({ used: ByteSize.bytes(400) }), used: 400, usedShare: 0.4, available: 600, availableShare: 0.6 },
    { counter: 'above the total', memory: Effect.succeed({ used: ByteSize.bytes(1500) }), used: 1000, usedShare: 1, available: 0, availableShare: 0 },
    { counter: 'without a used size', memory: Effect.succeed({}), used: 750, usedShare: 0.75, available: 250, availableShare: 0.25 },
    { counter: 'that cannot be read', memory: unreadable, used: 750, usedShare: 0.75, available: 250, availableShare: 0.25 },
])(
    'reports used and available memory that add up to the total with a counter $counter',
    Effect.fnUntraced(function* ({ memory, used, usedShare, available, availableShare }) {
        const metrics = yield* started('system').pipe(Effect.flatMap(collected), Effect.provideService(OsCounters, { memory }));
        assert.sameDeepMembers(metrics['system.memory.usage'] ?? [], [
            { attributes: { 'system.memory.state': 'used' }, value: used },
            { attributes: { 'system.memory.state': 'available' }, value: available },
        ]);
        assert.sameDeepMembers(metrics['system.memory.utilization'] ?? [], [
            { attributes: { 'system.memory.state': 'used' }, value: usedShare },
            { attributes: { 'system.memory.state': 'available' }, value: availableShare },
        ]);
    }),
);

it.effect(
    'reports paging by direction and fault type while the network counters cannot be read',
    Effect.fnUntraced(
        function* () {
            const metrics = yield* started('system').pipe(Effect.flatMap(collected));
            assert.deepStrictEqual(metrics['system.paging.faults'], [{ attributes: {}, value: 101 }]);
            assert.sameDeepMembers(metrics['system.paging.operations'] ?? [], [
                { attributes: { 'system.paging.direction': 'in', 'system.paging.fault.type': 'minor' }, value: 22 },
                { attributes: { 'system.paging.direction': 'out', 'system.paging.fault.type': 'minor' }, value: 33 },
                { attributes: { 'system.paging.direction': 'in', 'system.paging.fault.type': 'major' }, value: 44 },
                { attributes: { 'system.paging.direction': 'out', 'system.paging.fault.type': 'major' }, value: 55 },
            ]);
            assert.notProperty(metrics, 'system.network.io');
        },
        Effect.provideService(OsCounters, { memory: Effect.succeed({ paging: { faults: 101, pageins: 22, pageouts: 33, swapins: 44, swapouts: 55 } }), interfaces: unreadable }),
    ),
);

it.effect(
    'reports the traffic of each interface by direction while the memory counters cannot be read',
    Effect.fnUntraced(
        function* () {
            const metrics = yield* started('system').pipe(Effect.flatMap(collected));
            const points = (receive: number, transmit: number) => [
                { attributes: { 'network.interface.name': 'eth1', 'network.io.direction': 'receive' }, value: receive },
                { attributes: { 'network.interface.name': 'eth1', 'network.io.direction': 'transmit' }, value: transmit },
            ];
            assert.deepStrictEqual(Struct.pick(metrics, ['system.network.io', 'system.network.packet.count', 'system.network.errors', 'system.network.packet.dropped']), {
                'system.network.io': points(900, 2700),
                'system.network.packet.count': points(3, 6),
                'system.network.errors': points(4, 7),
                'system.network.packet.dropped': points(5, 8),
            });
        },
        Effect.provideService(OsCounters, { memory: unreadable, interfaces: Effect.succeed([{ name: 'eth1', traffic: { receive: { bytes: ByteSize.bytes(900), packets: 3, errors: 4, dropped: 5 }, transmit: { bytes: ByteSize.bytes(2700), packets: 6, errors: 7, dropped: 8 } } }]) }),
    ),
);

it.effect(
    'reports the threads, descriptors, virtual memory and disk traffic of the process',
    Effect.fnUntraced(
        function* () {
            const metrics = yield* started('process').pipe(Effect.flatMap(collected));
            assert.deepStrictEqual(Struct.pick(metrics, ['process.thread.count', 'process.unix.file_descriptor.count', 'process.memory.virtual', 'process.disk.io']), {
                'process.thread.count': [{ attributes: {}, value: 17 }],
                'process.unix.file_descriptor.count': [{ attributes: {}, value: 5 }],
                'process.memory.virtual': [{ attributes: {}, value: 8192 }],
                'process.disk.io': [
                    { attributes: { 'disk.io.direction': 'read' }, value: 12 },
                    { attributes: { 'disk.io.direction': 'write' }, value: 34 },
                ],
            });
        },
        Effect.provideService(OsCounters, { process: Effect.succeed({ threads: 17, descriptors: 5, virtual: ByteSize.bytes(8192), disk: { read: ByteSize.bytes(12), write: ByteSize.bytes(34) } }) }),
    ),
);
