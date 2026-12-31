import { createServer, type Server } from 'node:net';
import { totalmem } from 'node:os';
import { constants, PerformanceObserver } from 'node:perf_hooks';
import { getHeapSpaceStatistics, queryObjects } from 'node:v8';
import { assert, layer } from '@effect/vitest';
import { runtimeMetrics } from '@rasm/telemetry/metrics/runtime.node';
import { SystemStatistics } from '@rasm/telemetry/metrics/system-statistics.node';
import { Array, ByteSize, Cause, Effect, Layer, Logger, Metric, PlatformError, Queue, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMajorCollection = Schema.is(Schema.Struct({ detail: Schema.Struct({ kind: Schema.Literal(constants.NODE_PERFORMANCE_GC_MAJOR) }) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const allDisabled = { process: false } as const;

const transfer = { bytes: ByteSize.bytes(1200), packets: 10, errors: 1, drops: 2 };

const statistics: SystemStatistics['Service'] = {
    interfaces: Effect.succeed([{ name: 'en0', traffic: { receive: transfer, transmit: { ...transfer, bytes: ByteSize.bytes(3400) } } }]),
    memory: Effect.succeed({ available: ByteSize.bytes(4096), paging: { faults: 101, majorFaults: 7, swapins: 44, swapouts: 55 } }),
    process: Effect.succeed({ threads: 17, virtual: ByteSize.bytes(8192), descriptors: 19, disk: { read: ByteSize.bytes(500), write: ByteSize.bytes(900) } }),
};

const readMetrics = Effect.map(Metric.snapshot, (entries) =>
    entries.flatMap((entry) => {
        const { unit: _, ...attributes } = entry.attributes ?? {};
        return entry.type === 'Counter' || entry.type === 'Gauge' ? [{ id: entry.id, attributes, value: entry.type === 'Counter' ? entry.state.count : entry.state.value }] : [];
    }),
);

// --- [TESTS] ---------------------------------------------------------------------------

layer(
    Layer.sync(Metric.MetricRegistry, () => new Map()),
    { buildPerTest: true },
)('runtimeMetrics', (it) => {
    it.effect(
        'names system statistics by the semantic conventions, minor faults apart from major ones',
        Effect.fnUntraced(function* () {
            const rows = yield* readMetrics.pipe(Effect.provide(runtimeMetrics({ ...allDisabled, process: 'detailed', system: true })), Effect.provideService(SystemStatistics, statistics));
            const received = { 'network.interface.name': 'en0', 'network.io.direction': 'receive' };
            assert.includeDeepMembers(rows, [
                { id: 'process.thread.count', attributes: {}, value: 17 },
                { id: 'process.memory.virtual', attributes: {}, value: 8192 },
                { id: 'process.unix.file_descriptor.count', attributes: {}, value: 19 },
                { id: 'process.disk.io', attributes: { 'disk.io.direction': 'write' }, value: 900 },
                { id: 'system.memory.usage', attributes: { 'system.memory.state': 'available' }, value: 4096 },
                { id: 'system.memory.usage', attributes: { 'system.memory.state': 'used' }, value: totalmem() - 4096 },
                { id: 'system.paging.faults', attributes: { 'system.paging.fault.type': 'minor' }, value: 94 },
                { id: 'system.paging.faults', attributes: { 'system.paging.fault.type': 'major' }, value: 7 },
                { id: 'system.paging.operations', attributes: { 'system.paging.direction': 'out', 'system.paging.fault.type': 'major' }, value: 55 },
                { id: 'system.network.io', attributes: received, value: 1200 },
                { id: 'system.network.packet.dropped', attributes: received, value: 2 },
            ]);
            assert.isFalse(rows.some(({ id, attributes }) => id === 'system.paging.operations' && attributes['system.paging.fault.type'] === 'minor'));
        }),
    );

    it.effect.each([
        { enabledMetrics: { process: 'basic' as const }, expected: ['process.cpu.time', 'process.memory.usage'] },
        { enabledMetrics: { resources: true }, expected: ['v8js.resource.active'] },
        { enabledMetrics: { heap: true }, expected: ['v8js.memory.heap.space.available_size', 'v8js.memory.heap.space.physical_size', 'v8js.memory.heap.space.size', 'v8js.memory.heap.used'] },
        { enabledMetrics: {}, expected: [] },
    ])(
        'reads $expected alone where a program chooses $enabledMetrics',
        Effect.fnUntraced(function* ({ enabledMetrics, expected }) {
            const rows = yield* readMetrics.pipe(Effect.provide(Layer.provide(runtimeMetrics({ ...allDisabled, ...enabledMetrics }), SystemStatistics.layer)));
            assert.deepStrictEqual(Array.dedupe(rows.map(({ id }) => id)).toSorted(), expected);
        }),
    );

    it.effect(
        'keeps the figures Node itself holds when a system statistic fails, and names the failure',
        Effect.fnUntraced(function* () {
            const failure = Effect.fail(PlatformError.systemError({ _tag: 'PermissionDenied', module: 'SystemStatistics', method: 'process' }));
            const loggedCauses = yield* Queue.unbounded<string>();
            const logger = Logger.layer([Logger.make(({ cause }) => Queue.offerUnsafe(loggedCauses, Cause.pretty(cause)))]);
            const rows = yield* readMetrics.pipe(Effect.provide(Layer.provideMerge(runtimeMetrics({ ...allDisabled, process: 'detailed' }), logger)), Effect.provideService(SystemStatistics, { ...statistics, process: failure }));
            assert.deepStrictEqual(
                Array.dedupe(rows.filter(({ value }) => value > 0).map(({ id }) => id))
                    .filter((id) => /cpu|descriptor|memory|thread|uptime/v.test(id))
                    .toSorted(),
                ['process.cpu.time', 'process.memory.usage', 'process.uptime'],
            );
            assert.include(yield* Queue.take(loggedCauses), 'PermissionDenied: SystemStatistics.process');
        }),
    );

    it.effect(
        'reads V8 heap spaces and the event loop, whose delays start empty',
        Effect.fnUntraced(function* () {
            const rows = yield* readMetrics.pipe(Effect.provide(Layer.provide(runtimeMetrics({ process: false, heap: true, eventLoop: {} }), SystemStatistics.layer)));
            assert.strictEqual(rows.filter(({ id }) => id === 'v8js.memory.heap.used').length, getHeapSpaceStatistics().length);
            const values = Record.fromIterableWith(rows, ({ id, value }) => [id, value]);
            assert.include(values, { 'nodejs.eventloop.delay.min': 0, 'nodejs.eventloop.delay.p99': 0 });
            assert.isTrue(values['nodejs.eventloop.utilization'] !== undefined && values['nodejs.eventloop.utilization'] <= 1);
        }),
    );

    it.effect(
        'counts the active resources of a type, and lets go of those that closed',
        Effect.fnUntraced(function* () {
            const listen = Effect.acquireRelease(
                Effect.callback<Server>((resume) => {
                    const server = createServer().listen(0, '127.0.0.1', () => resume(Effect.succeed(server)));
                }),
                (server) =>
                    Effect.callback<void>((resume) => {
                        server.close(() => resume(Effect.void));
                    }),
            );
            yield* runtimeMetrics({ ...allDisabled, resources: true }).pipe(Layer.provide(SystemStatistics.layer), Layer.build);
            const servers = Effect.map(readMetrics, (rows) => rows.filter(({ attributes }) => attributes['v8js.resource.type'] === 'TCPServerWrap').reduce((sum, { value }) => sum + Number(value), 0));
            const initialCount = yield* servers;
            const openCount = yield* Effect.all([listen, listen, listen]).pipe(Effect.andThen(servers), Effect.andThen(servers), Effect.scoped);
            assert.strictEqual(openCount - initialCount, 3);
            assert.strictEqual(yield* Effect.andThen(Effect.yieldNow, servers).pipe(Effect.repeat({ until: (count) => count === initialCount })), initialCount);
        }),
    );

    it.effect(
        'times each collection in seconds by its type',
        Effect.fnUntraced(function* () {
            yield* runtimeMetrics({ ...allDisabled, garbageCollection: true }).pipe(Layer.provide(SystemStatistics.layer), Layer.build);
            yield* Effect.callback<void>((resume) => {
                const observer = new PerformanceObserver((batch) =>
                    batch
                        .getEntries()
                        .filter(isMajorCollection)
                        .forEach(() => resume(Effect.void)),
                );
                observer.observe({ entryTypes: ['gc'] });
                queryObjects(PerformanceObserver);
                return Effect.sync(() => observer.disconnect());
            });
            const duration = (yield* Metric.snapshot).find(({ id, attributes }) => id === 'v8js.gc.duration' && attributes?.['v8js.gc.type'] === 'major');
            assert.isTrue(duration?.type === 'Histogram' && duration.state.count > 0 && duration.state.sum > 0 && duration.state.sum < 10);
        }),
    );
});
