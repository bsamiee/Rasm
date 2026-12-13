import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Vision } from '@rasm/darwin/frameworks/vision';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { OsCounters } from '@rasm/telemetry/metrics/os-counters';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Layer, Option, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RECORDS = Array.make(100, 1000);
const FRAMES = Array.make({ width: 480, height: 270 }, { width: 1920, height: 1080 });
const LANGUAGES = [new Intl.Locale('en-US')];

// --- [COMPOSITION] ---------------------------------------------------------------------

const ffi = Layer.effect(Ffi, Ffi.make);
const coreFoundation = Layer.effect(CoreFoundation, CoreFoundation.make);
const processes = Layer.effect(Processes, Processes.make).pipe(Layer.provide(coreFoundation));

describe('@rasm/darwin', () => {
    it('unified log writes through darwin_unified_log_write', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runSyncWith(yield* Layer.build(UnifiedLog.pipe(Layer.provide(ffi))));
            const write = run(SystemLog.use((log) => log.open('com.rasm.bench')));
            const rows = Array.map(RECORDS, (count) => {
                const lines = Array.makeBy(count, (index) => `record ${index} of ${count}`);
                return [
                    BenchmarkCase.sync(bench, `unifiedLog.write ${count} records`, {
                        work: () => lines.map((line) => write('bench', 'Warn', () => line)).length,
                        validate: (written) => assert.strictEqual(written, count),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));

    it('process table snapshot through proc_listallpids, proc_pidinfo, and proc_pid_rusage', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Layer.build(processes.pipe(Layer.provide(ffi))));
            const snapshot = Processes.use(({ list, resourceUsage }) => list.pipe(Effect.flatMap((listed) => Effect.forEach(listed, (process) => Effect.option(resourceUsage(process))))));
            yield* Effect.promise(() =>
                bench.compare(
                    BenchmarkCase.async(bench, 'processes.snapshot all pids', {
                        work: () => run(snapshot),
                        validate: (usages) => assert.isAbove(Array.getSomes(usages).length, 0),
                        fingerprint: Struct.get('length'),
                    }),
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('kernel statistics through sysctl ifmib and host_statistics64', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Layer.build(KernelStatistics.pipe(Layer.provide(processes), Layer.provide(ffi))));
            const sample = OsCounters.use(({ interfaces, memory }) => Effect.all({ interfaces: Option.fromUndefinedOr(interfaces).pipe(Effect.fromOption, Effect.flatten), memory: Option.fromUndefinedOr(memory).pipe(Effect.fromOption, Effect.flatten) }));
            yield* Effect.promise(() =>
                bench.compare(
                    BenchmarkCase.async(bench, 'kernelStatistics.sample every interface', {
                        work: () => run(sample),
                        validate: ({ interfaces, memory }) => {
                            assert.isAbove(interfaces.length, 0);
                            assert.isDefined(memory.paging);
                        },
                        fingerprint: ({ interfaces }) => interfaces.map(Struct.get('name')),
                    }),
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise));

    it('Vision text recognition through CGImageCreate and darwin_vision polling', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Layer.build(Vision.make.pipe(Layer.effect(Vision), Layer.provide([coreFoundation, Layer.effect(Notifications, Notifications.make), SecureRandom.layerWebCrypto]), Layer.provide(ffi))));
            const rows = Array.map(FRAMES, ({ width, height }) => {
                const image = { width, height, data: new Uint8ClampedArray(width * height * 4).fill(255) };
                return [
                    BenchmarkCase.async(bench, `vision.recognizeText ${width}x${height} rgba`, {
                        work: () => run(Vision.use((vision) => vision.recognizeText(image, { languages: LANGUAGES, words: [], level: 'Fast' }))),
                        validate: (lines) => assert.deepStrictEqual(lines, []),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
