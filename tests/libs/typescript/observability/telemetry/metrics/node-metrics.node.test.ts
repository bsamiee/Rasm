import { availableParallelism, totalmem } from 'node:os';
import process from 'node:process';
import { describe, expect, it } from '@effect/vitest';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { ByteSize, Effect, Layer, Number, PlatformError } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';
import { Reader } from '#/metric-reader';

// --- [OPERATIONS] ----------------------------------------------------------------------

const missing = (path: string, kind: 'NotFound' | 'PermissionDenied' | 'Unknown' = 'NotFound') => PlatformError.systemError({ _tag: kind, module: 'FileSystem', method: 'readFileString', pathOrDescriptor: path });

const meter = (selected: NonNullable<Parameters<typeof NodeTelemetry.layer>[0]['metrics']>['collect']) => {
    const reader = new Reader();
    const telemetry = NodeTelemetry.layer({ resource: { serviceName: 'metric-fixture' }, sinks: [], sdk: { spanProcessors: [], logRecordProcessors: [], metricReaders: [reader] }, metrics: { collect: selected } });
    const collect = Effect.promise(() => reader.collect()).pipe(
        Effect.map(({ errors, resourceMetrics }) => ({ errors, records: resourceMetrics.scopeMetrics.flatMap(({ metrics }) => metrics.map(({ descriptor, dataPoints }) => ({ name: descriptor.name, points: dataPoints.map(({ attributes, value }) => ({ attributes, value })) }))) })),
    );
    return { telemetry, collect };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Node metric collection', () => {
    it.effect('omits utilization on the initial process sample, then divides CPU-time deltas by elapsed seconds and CPUs', () =>
        Effect.gen(function* () {
            const { telemetry, collect } = meter(['process']);
            const cpu = vi.spyOn(process, 'cpuUsage').mockReturnValue({ user: 3_000_000, system: 1_000_000 });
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
        }).pipe(Effect.provideService(OsCounters, { memory: Effect.succeed({ used: ByteSize.bytes(BigInt(totalmem()) + 1024n) }), interfaces: Effect.fail(missing('/proc/net/dev', 'Unknown')) })),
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
