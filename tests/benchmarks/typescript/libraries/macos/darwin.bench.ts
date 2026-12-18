import { pid } from 'node:process';
import { Workload } from '@rasm/bench/workload';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Vision } from '@rasm/darwin/frameworks/vision';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { Array, Effect, identity, Layer, Option, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LANGUAGES = [new Intl.Locale('en-US')];

// --- [COMPOSITION] ---------------------------------------------------------------------

const ffi = Layer.effect(Ffi, Ffi.make);
const coreFoundation = Layer.effect(CoreFoundation, CoreFoundation.make);
const processes = Layer.effect(Processes, Processes.make).pipe(Layer.provide([coreFoundation, Layer.effect(Notifications, Notifications.make)]));

describe('@rasm/darwin', () => {
    it('unified log writes through darwin_unified_log_write', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runSyncWith(yield* Layer.build(UnifiedLog.pipe(Layer.provide(ffi))));
            const write = run(SystemLog.use((log) => log.open('com.rasm.bench')));
            yield* Effect.promise(() =>
                Workload.measure(
                    bench,
                    [100, 1000].map((count) => [count, Array.makeBy(count, (index) => `record ${index} of ${count}`)] as const),
                    (workload) => [workload('unifiedLog.write records', { work: (lines) => lines.map((line) => write('bench', 'Warn', () => line)).length, verify: (written, lines) => assert.strictEqual(written, lines.length), cost: identity })],
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('process table snapshot through proc_listallpids, proc_pidinfo, and proc_pid_rusage', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Layer.build(processes.pipe(Layer.provide(ffi))));
            const snapshot = Processes.use(({ list, resourceUsage }) =>
                list.pipe(
                    Effect.flatMap((listed) =>
                        Effect.forEach(listed, (process) =>
                            resourceUsage(process).pipe(
                                Effect.option,
                                Effect.map((usage) => ({ process, usage })),
                            ),
                        ),
                    ),
                ),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, [[1, snapshot]], (workload) => [
                    workload('processes.snapshot all pids', { work: (listing) => run(listing), verify: (rows) => assert.isTrue(rows.some(({ process, usage }) => process.pid === pid && Option.isSome(usage))), digest: (rows) => rows.filter(({ process }) => process.pid === pid).length }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('kernel statistics through sysctl ifmib and host_statistics64', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Layer.build(KernelStatistics.pipe(Layer.provide(processes), Layer.provide(ffi))));
            const sample = OsCounters.use(({ interfaces, memory }) => Effect.all({ interfaces: Option.fromUndefinedOr(interfaces).pipe(Effect.fromOption, Effect.flatten), memory: Option.fromUndefinedOr(memory).pipe(Effect.fromOption, Effect.flatten) }));
            yield* Effect.promise(() =>
                Workload.measure(bench, [[1, sample]], (workload) => [
                    workload('kernelStatistics.sample every interface', {
                        work: (reading) => run(reading),
                        verify: ({ interfaces, memory }) => {
                            assert.isAbove(interfaces.length, 0);
                            assert.isDefined(memory.paging);
                        },
                        digest: ({ interfaces }) => interfaces.map(Struct.get('name')),
                    }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('Vision text recognition through CGImageCreate and darwin_vision polling', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Layer.build(Vision.make.pipe(Layer.effect(Vision), Layer.provide([coreFoundation, Layer.effect(Notifications, Notifications.make), SecureRandom.layerWebCrypto]), Layer.provide(ffi))));
            const frames = [
                { width: 480, height: 270 },
                { width: 1920, height: 1080 },
            ].map(({ width, height }) => [width * height, { width, height, data: new Uint8ClampedArray(width * height * 4).fill(255) }] as const);
            yield* Effect.promise(() =>
                Workload.measure(bench, frames, (workload) => [workload('vision.recognizeText rgba pixels', { work: (image) => run(Vision.use((vision) => vision.recognizeText(image, { languages: LANGUAGES, words: [], level: 'Fast' }))), verify: (lines) => assert.deepStrictEqual(lines, []), cost: Math.sqrt })]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
