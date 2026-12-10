import { availableParallelism, totalmem } from 'node:os';
import process from 'node:process';
import { describe, expect, it } from '@effect/vitest';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { ByteSize, Effect, FileSystem, Layer, Number, PlatformError } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';
import { Reader } from '#/reader';

// --- [OPERATIONS] ----------------------------------------------------------------------

const missing = (path: string, kind: 'NotFound' | 'PermissionDenied' | 'Unknown' = 'NotFound') => PlatformError.systemError({ _tag: kind, module: 'FileSystem', method: 'readFileString', pathOrDescriptor: path });

const proc = (files: Readonly<Record<string, string>>, descriptors: readonly string[] = []) =>
    OsCounters.linux.pipe(
        Layer.provide(
            Layer.succeed(
                FileSystem.FileSystem,
                FileSystem.makeNoop({
                    readFileString: (path) => Effect.fromNullishOr(files[path]).pipe(Effect.mapError(() => missing(path))),
                    readDirectory: () => Effect.succeed([...descriptors]),
                }),
            ),
        ),
    );

const meter = (selected: NonNullable<Parameters<typeof NodeTelemetry.layer>[0]['metrics']>['collect']) => {
    const reader = new Reader();
    const telemetry = NodeTelemetry.layer({ resource: { serviceName: 'metric-fixture' }, sinks: [], sdk: { spanProcessors: [], logRecordProcessors: [], metricReaders: [reader] }, metrics: { collect: selected } });
    const collect = Effect.promise(() => reader.collect()).pipe(
        Effect.map(({ errors, resourceMetrics }) => ({
            errors,
            records: resourceMetrics.scopeMetrics.flatMap(({ metrics }) => metrics.map(({ descriptor, dataPoints }) => ({ name: descriptor.name, points: dataPoints.map(({ attributes, value }) => ({ attributes, value })) }))),
        })),
    );
    return { telemetry, collect };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('OsCounters.linux', () => {
    it.effect('reads RX and TX columns independently and discards malformed interface rows', () =>
        Effect.gen(function* () {
            const counters = yield* OsCounters;

            expect(yield* counters.interfaces ?? Effect.die('network probe missing')).toStrictEqual([{ name: 'eth0', traffic: { receive: { bytes: ByteSize.bytes(12_345_678_901_234n), packets: 11, errors: 12, dropped: 13 }, transmit: { bytes: ByteSize.bytes(912), packets: 21, errors: 22, dropped: 23 } } }]);
        }).pipe(Effect.provide(proc({ '/proc/net/dev': 'Inter-| Receive | Transmit\n face |bytes packets errs drop\n eth0: 12345678901234 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0\n broken: -1 11 12 13 0 0 0 0 912 21 22 23 0 0 0 0\n short: 1 2 3\n' }))),
    );

    it.effect('decodes independent VM paging and process units, excluding the enumerating descriptor', () =>
        Effect.gen(function* () {
            const counters = yield* OsCounters;

            expect(yield* counters.memory ?? Effect.die('memory probe missing')).toStrictEqual({ paging: { faults: 101, pageins: 22, pageouts: 33, swapins: 44, swapouts: 55 } });
            expect(yield* counters.process ?? Effect.die('process probe missing')).toStrictEqual({
                threads: 17,
                virtual: ByteSize.bytes(8192),
                descriptors: 2,
                disk: { read: ByteSize.bytes(12_345), write: ByteSize.bytes(98_765) },
            });
        }).pipe(
            Effect.provide(
                proc(
                    {
                        '/proc/vmstat': 'pgfault 101\npgpgin 22\npgpgout 33\npswpin 44\npswpout 55\nextra 66\n',
                        '/proc/self/status': 'Name: fixture\nThreads:\t17\nVmSize:\t8 kB\n',
                        '/proc/self/io': 'read_bytes: 12345\nwrite_bytes: 98765\n',
                    },
                    ['0', '1', '2'],
                ),
            ),
        ),
    );

    it.effect('returns missing data rather than fabricated zeros for absent optional proc files', () =>
        Effect.gen(function* () {
            const counters = yield* OsCounters;

            expect(yield* counters.memory ?? Effect.die('memory probe missing')).toStrictEqual({ paging: undefined });
            expect(yield* counters.process ?? Effect.die('process probe missing')).toStrictEqual({ descriptors: 0, disk: undefined });
            expect(yield* counters.interfaces ?? Effect.die('network probe missing')).toStrictEqual([]);
        }).pipe(Effect.provide(proc({}))),
    );

    it.effect.each(['PermissionDenied', 'Unknown'] as const)('handles $0 according to the proc read error contract', (kind) =>
        Effect.gen(function* () {
            const failure = missing('/proc/net/dev', kind);
            const counters = yield* OsCounters;
            const probe = counters.interfaces ?? Effect.die('network probe missing');

            expect(yield* Effect.result(probe)).toMatchObject(kind === 'PermissionDenied' ? { _tag: 'Success', success: [] } : { _tag: 'Failure', failure });
        }).pipe(Effect.provide(OsCounters.linux.pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, FileSystem.makeNoop({ readFileString: (path) => Effect.fail(missing(path, kind)) })))))),
    );
});

describe('Node metric collection', () => {
    it.effect('omits utilization on the initial process sample, then divides CPU-time deltas by elapsed seconds and CPUs', () =>
        Effect.gen(function* () {
            const { telemetry, collect } = meter(['process']);
            const cpu = yield* Effect.acquireRelease(
                Effect.sync(() => vi.spyOn(process, 'cpuUsage').mockReturnValue({ user: 3_000_000, system: 1_000_000 })),
                (spy) =>
                    Effect.sync(() => {
                        spy.mockRestore();
                    }),
            );
            yield* Layer.build(telemetry);
            const initial = yield* collect;

            expect(initial.errors).toStrictEqual([]);

            expect(initial.records.find(({ name }) => name === 'process.cpu.utilization')).toBeUndefined();
            expect(initial.records.find(({ name }) => name === 'process.cpu.time')?.points).toStrictEqual(
                expect.arrayContaining([
                    { attributes: { 'cpu.mode': 'user' }, value: 3 },
                    { attributes: { 'cpu.mode': 'system' }, value: 1 },
                ]),
            );

            cpu.mockReturnValue({ user: 3_500_000, system: 1_250_000 });
            yield* TestClock.adjust('2 seconds');

            const next = yield* collect;

            expect(next.errors).toStrictEqual([]);
            expect(next.records.find(({ name }) => name === 'process.cpu.utilization')?.points).toStrictEqual(
                expect.arrayContaining([
                    { attributes: { 'cpu.mode': 'user' }, value: 0.25 / availableParallelism() },
                    { attributes: { 'cpu.mode': 'system' }, value: 0.125 / availableParallelism() },
                ]),
            );
        }),
    );

    it.effect('clamps reported memory use to total capacity while collecting unrelated probes', () =>
        Effect.gen(function* () {
            const { telemetry, collect } = meter(['system']);
            yield* Layer.build(telemetry);
            const { errors, records } = yield* collect;

            expect(errors).toStrictEqual([]);

            expect(records.find(({ name }) => name === 'system.memory.usage')?.points).toStrictEqual(
                expect.arrayContaining([
                    { attributes: { 'system.memory.state': 'used' }, value: totalmem() },
                    { attributes: { 'system.memory.state': 'available' }, value: 0 },
                ]),
            );

            expect(records.find(({ name }) => name === 'system.memory.utilization')?.points).toStrictEqual(
                expect.arrayContaining([
                    { attributes: { 'system.memory.state': 'used' }, value: 1 },
                    { attributes: { 'system.memory.state': 'available' }, value: 0 },
                ]),
            );

            expect(records.find(({ name }) => name === 'system.network.io')).toBeUndefined();
        }).pipe(
            Effect.provideService(OsCounters, {
                memory: Effect.succeed({ used: ByteSize.bytes(BigInt(totalmem()) + 1024n) }),
                interfaces: Effect.fail(missing('/proc/net/dev', 'Unknown')),
            }),
        ),
    );

    it.effect('emits directional network counters even when the memory probe fails', () =>
        Effect.gen(function* () {
            const { telemetry, collect } = meter(['system']);
            yield* Layer.build(telemetry);
            const { errors, records } = yield* collect;

            expect(errors).toStrictEqual([]);

            expect(records.find(({ name }) => name === 'system.network.io')?.points).toStrictEqual(
                expect.arrayContaining([
                    { attributes: { 'network.interface.name': 'eth1', 'network.io.direction': 'receive' }, value: 900 },
                    { attributes: { 'network.interface.name': 'eth1', 'network.io.direction': 'transmit' }, value: 2700 },
                ]),
            );

            const usage = records.find(({ name }) => name === 'system.memory.usage')?.points ?? [];

            expect(usage).toHaveLength(2);
            expect(usage.every(({ value }) => typeof value === 'number' && value >= 0 && value <= totalmem())).toBe(true);
            expect(Number.sumAll(usage.flatMap(({ value }) => (typeof value === 'number' ? [value] : [])))).toBe(totalmem());
        }).pipe(
            Effect.provideService(OsCounters, {
                memory: Effect.fail(missing('/proc/vmstat', 'Unknown')),
                interfaces: Effect.succeed([{ name: 'eth1', traffic: { receive: { bytes: ByteSize.bytes(900), packets: 3, errors: 4, dropped: 5 }, transmit: { bytes: ByteSize.bytes(2700), packets: 6, errors: 7, dropped: 8 } } }]),
            }),
        ),
    );
});
