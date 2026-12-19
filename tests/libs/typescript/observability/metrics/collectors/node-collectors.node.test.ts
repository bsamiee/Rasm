import { cpus } from 'node:os';
import process from 'node:process';
import { assert, it } from '@effect/vitest';
import { HostCollector } from '@rasm/metrics/collectors/host.node';
import { OsCounters } from '@rasm/metrics/collectors/os-counters';
import { V8Collector } from '@rasm/metrics/collectors/v8.node';
import { Array, ByteSize, Effect, Layer, Metric, Number, PlatformError, Predicate, Record, Result, Struct } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

vi.mock(import('node:os'), async (importOriginal) => ({ ...(await importOriginal()), availableParallelism: () => 4, totalmem: () => 1000, freemem: () => 250, cpus: vi.fn<typeof cpus>(() => []) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const collected = Effect.map(Metric.snapshot, (entries) =>
    Record.map(
        Array.groupBy(
            Array.filterMap(entries, (entry) => {
                const value = (entry.type === 'Counter' ? entry.state.count : undefined) ?? (entry.type === 'Gauge' ? entry.state.value : undefined);
                return value === undefined ? Result.failVoid : Result.succeed({ id: entry.id, attributes: Record.remove(entry.attributes ?? {}, 'unit'), value });
            }),
            Struct.get('id'),
        ),
        Array.map(Struct.omit(['id'])),
    ),
);

const unreadable = Effect.fail(PlatformError.systemError({ _tag: 'Unknown', module: 'FileSystem', method: 'readFileString' }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'divides the CPU time of the process by elapsed time and CPUs and reports memory utilization and disk operations',
    Effect.fnUntraced(
        function* () {
            const baseUsage = process.resourceUsage();
            const usage = vi.spyOn(process, 'cpuUsage').mockReturnValue({ user: 3_000_000, system: 1_000_000 });
            vi.spyOn(process.memoryUsage, 'rss').mockReturnValue(250);
            vi.spyOn(process, 'resourceUsage').mockReturnValue({ ...baseUsage, fsRead: 11, fsWrite: 29 });
            yield* Layer.build(HostCollector.layer({ scopes: ['process'] }));
            const first = yield* collected;
            assert.sameDeepMembers(first['process.cpu.time'] ?? [], [
                { attributes: { 'cpu.mode': 'user' }, value: 3 },
                { attributes: { 'cpu.mode': 'system' }, value: 1 },
            ]);
            assert.sameDeepMembers(first['process.cpu.utilization'] ?? [], [
                { attributes: { 'cpu.mode': 'user' }, value: 0 },
                { attributes: { 'cpu.mode': 'system' }, value: 0 },
            ]);
            assert.deepStrictEqual(first['process.memory.utilization'], [{ attributes: {}, value: 0.25 }]);
            assert.sameDeepMembers(first['process.disk.operations'] ?? [], [
                { attributes: { 'disk.io.direction': 'read' }, value: 11n },
                { attributes: { 'disk.io.direction': 'write' }, value: 29n },
            ]);
            usage.mockReturnValue({ user: 3_500_000, system: 1_250_000 });
            yield* TestClock.adjust('2 seconds');
            assert.sameDeepMembers((yield* collected)['process.cpu.utilization'] ?? [], [
                { attributes: { 'cpu.mode': 'user' }, value: 0.0625 },
                { attributes: { 'cpu.mode': 'system' }, value: 0.03125 },
            ]);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'reports logical CPU count, frequency, and utilization per mode from the second collection',
    Effect.fnUntraced(
        function* () {
            const first = [{ model: '', speed: 2400, times: { user: 1000, nice: 0, sys: 500, idle: 2500, irq: 0 } }];
            const second = [{ model: '', speed: 2400, times: { user: 1250, nice: 0, sys: 625, idle: 3125, irq: 0 } }];
            vi.mocked(cpus).mockReturnValueOnce(first).mockReturnValueOnce(first).mockReturnValueOnce(second);
            yield* Layer.build(HostCollector.layer({ scopes: ['system'] }));
            const initial = yield* collected;
            assert.deepStrictEqual(initial['system.cpu.logical.count'], [{ attributes: {}, value: 1n }]);
            assert.deepStrictEqual(initial['system.cpu.frequency'], [{ attributes: { 'cpu.logical_number': '0' }, value: 2_400_000_000 }]);
            assert.sameDeepMembers(
                initial['system.cpu.utilization'] ?? [],
                ['user', 'nice', 'system', 'idle', 'interrupt'].map((mode) => ({ attributes: { 'cpu.mode': mode, 'cpu.logical_number': '0' }, value: 0 })),
            );
            assert.sameDeepMembers(
                (yield* collected)['system.cpu.utilization'] ?? [],
                Record.toEntries({ user: 0.25, nice: 0, system: 0.125, idle: 0.625, interrupt: 0 }).map(([mode, value]) => ({ attributes: { 'cpu.mode': mode, 'cpu.logical_number': '0' }, value })),
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect.each([
    { counter: 'below the total', memory: Effect.succeed({ used: ByteSize.bytes(400) }), used: 400n, usedShare: 0.4, available: 600n, availableShare: 0.6 },
    { counter: 'above the total', memory: Effect.succeed({ used: ByteSize.bytes(1500) }), used: 1000n, usedShare: 1, available: 0n, availableShare: 0 },
    { counter: 'without a used size', memory: Effect.succeed({}), used: 750n, usedShare: 0.75, available: 250n, availableShare: 0.25 },
    { counter: 'that cannot be read', memory: unreadable, used: 750n, usedShare: 0.75, available: 250n, availableShare: 0.25 },
])(
    'reports used and available memory that add up to the total with a counter $counter',
    Effect.fnUntraced(function* ({ memory, used, usedShare, available, availableShare }) {
        const metrics = yield* Layer.build(HostCollector.layer({ scopes: ['system'] })).pipe(Effect.andThen(collected), Effect.provideService(OsCounters, { memory }), Effect.provideService(Metric.MetricRegistry, new Map()));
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
            yield* Layer.build(HostCollector.layer({ scopes: ['system'] }));
            const metrics = yield* collected;
            assert.deepStrictEqual(metrics['system.paging.faults'], [{ attributes: {}, value: 101n }]);
            assert.sameDeepMembers(metrics['system.paging.operations'] ?? [], [
                { attributes: { 'system.paging.direction': 'in', 'system.paging.fault.type': 'minor' }, value: 22n },
                { attributes: { 'system.paging.direction': 'out', 'system.paging.fault.type': 'minor' }, value: 33n },
                { attributes: { 'system.paging.direction': 'in', 'system.paging.fault.type': 'major' }, value: 44n },
                { attributes: { 'system.paging.direction': 'out', 'system.paging.fault.type': 'major' }, value: 55n },
            ]);
            assert.notProperty(metrics, 'system.network.io');
        },
        Effect.provideService(OsCounters, { memory: Effect.succeed({ paging: { faults: 101, pageins: 22, pageouts: 33, swapins: 44, swapouts: 55 } }), interfaces: unreadable }),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'reports the traffic of each interface by direction while the memory counters cannot be read',
    Effect.fnUntraced(
        function* () {
            yield* Layer.build(HostCollector.layer({ scopes: ['system'] }));
            const metrics = yield* collected;
            const points = (receive: bigint, transmit: bigint) => [
                { attributes: { 'network.interface.name': 'eth1', 'network.io.direction': 'receive' }, value: receive },
                { attributes: { 'network.interface.name': 'eth1', 'network.io.direction': 'transmit' }, value: transmit },
            ];
            assert.deepStrictEqual(Struct.pick(metrics, ['system.network.io', 'system.network.packet.count', 'system.network.errors', 'system.network.packet.dropped']), {
                'system.network.io': points(900n, 2700n),
                'system.network.packet.count': points(3n, 6n),
                'system.network.errors': points(4n, 7n),
                'system.network.packet.dropped': points(5n, 8n),
            });
        },
        Effect.provideService(OsCounters, { memory: unreadable, interfaces: Effect.succeed([{ name: 'eth1', traffic: { receive: { bytes: ByteSize.bytes(900), packets: 3, errors: 4, dropped: 5 }, transmit: { bytes: ByteSize.bytes(2700), packets: 6, errors: 7, dropped: 8 } } }]) }),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'reports the threads, descriptors, virtual memory and disk traffic of the process',
    Effect.fnUntraced(
        function* () {
            yield* Layer.build(HostCollector.layer({ scopes: ['process'] }));
            const metrics = yield* collected;
            assert.deepStrictEqual(Struct.pick(metrics, ['process.thread.count', 'process.unix.file_descriptor.count', 'process.memory.virtual', 'process.disk.io']), {
                'process.thread.count': [{ attributes: {}, value: 17n }],
                'process.unix.file_descriptor.count': [{ attributes: {}, value: 5n }],
                'process.memory.virtual': [{ attributes: {}, value: 8192n }],
                'process.disk.io': [
                    { attributes: { 'disk.io.direction': 'read' }, value: 12n },
                    { attributes: { 'disk.io.direction': 'write' }, value: 34n },
                ],
            });
        },
        Effect.provideService(OsCounters, { process: Effect.succeed({ threads: 17, descriptors: 5, virtual: ByteSize.bytes(8192), disk: { read: ByteSize.bytes(12), write: ByteSize.bytes(34) } }) }),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'gates empty event loop delay histograms and baselines event loop time under delta temporality',
    Effect.fnUntraced(function* () {
        const deltaMetrics = yield* Layer.build(V8Collector.layer({ scopes: ['eventLoop'], temporality: 'delta' })).pipe(Effect.andThen(collected), Effect.scoped, Effect.provideService(Metric.MetricRegistry, new Map()));
        const cumulativeMetrics = yield* Layer.build(V8Collector.layer({ scopes: ['eventLoop'], temporality: 'cumulative' })).pipe(Effect.andThen(collected), Effect.scoped, Effect.provideService(Metric.MetricRegistry, new Map()));
        const delayNames = ['min', 'max', 'mean', 'stddev', 'p50', 'p90', 'p99'] as const;
        assert.deepStrictEqual(
            delayNames.map((stat) => deltaMetrics[`nodejs.eventloop.delay.${stat}`]?.[0]?.value),
            [0, 0, 0, 0, 0, 0, 0],
        );
        const utilization = deltaMetrics['nodejs.eventloop.utilization']?.[0]?.value;
        assert.isTrue(Predicate.isNumber(utilization) && Number.Number.isFinite(utilization) && utilization >= 0 && utilization <= 1);
        const deltaActive = deltaMetrics['nodejs.eventloop.time']?.find(({ attributes }) => attributes['nodejs.eventloop.state'] === 'active')?.value;
        const cumulativeActive = cumulativeMetrics['nodejs.eventloop.time']?.find(({ attributes }) => attributes['nodejs.eventloop.state'] === 'active')?.value;
        assert.isTrue(Predicate.isNumber(deltaActive) && Predicate.isNumber(cumulativeActive) && deltaActive >= 0 && deltaActive <= cumulativeActive);
    }),
);

it.effect(
    'reports V8 heap spaces, GC duration, and bounded active resources without overwriting or prematurely deleting _OTHER',
    Effect.fnUntraced(
        function* () {
            const activeResources = vi
                .spyOn(process, 'getActiveResourcesInfo')
                .mockReturnValueOnce(['Timeout', 'TCPWrap', 'Timeout', 'PipeWrap', 'TTYWrap', '_OTHER'])
                .mockReturnValueOnce(['Timeout', 'TTYWrap'])
                .mockReturnValueOnce(['Timeout']);
            yield* Layer.build(V8Collector.layer({ scopes: ['v8'], maxResourceTypes: 2, pollInterval: '1 second' }));
            yield* V8Collector.instruments.gcDuration.record(0.012, { 'v8js.gc.type': 'minor' });
            const first = yield* collected;
            assert.deepStrictEqual(
                ['v8js.memory.heap.space.size', 'v8js.memory.heap.used', 'v8js.memory.heap.space.available_size', 'v8js.memory.heap.space.physical_size'].map((id) => first[id]?.length),
                [14, 14, 14, 14],
            );
            assert.sameDeepMembers(first['v8js.resource.active'] ?? [], [
                { attributes: { 'v8js.resource.type': 'Timeout' }, value: 2n },
                { attributes: { 'v8js.resource.type': 'TCPWrap' }, value: 1n },
                { attributes: { 'v8js.resource.type': '_OTHER' }, value: 3n },
            ]);
            const gc = (yield* Metric.snapshot).find((entry) => entry.id === 'v8js.gc.duration');
            assert.isTrue(gc !== undefined && gc.type === 'Histogram' && gc.state.count === 1 && gc.state.sum === 0.012 && gc.attributes?.['v8js.gc.type'] === 'minor');
            yield* TestClock.adjust('1 second');
            assert.sameDeepMembers((yield* collected)['v8js.resource.active'] ?? [], [
                { attributes: { 'v8js.resource.type': 'Timeout' }, value: 1n },
                { attributes: { 'v8js.resource.type': '_OTHER' }, value: 1n },
            ]);
            yield* TestClock.adjust('1 second');
            assert.sameDeepMembers((yield* collected)['v8js.resource.active'] ?? [], [{ attributes: { 'v8js.resource.type': 'Timeout' }, value: 1n }]);
            assert.strictEqual(activeResources.mock.calls.length, 3);
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
