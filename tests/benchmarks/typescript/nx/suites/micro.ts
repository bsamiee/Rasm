import { fileURLToPath } from 'node:url';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Micro } from '@rasm/testing/nx/micro';
import { Array, Effect, Record, Schema } from 'effect';
import { createVitest } from 'vitest/node';
import type { Context } from '#/context';

// --- [MODELS] --------------------------------------------------------------------------

const Meta = Schema.Struct({ micro: Micro.Metadata });

// --- [COMPOSITION] ---------------------------------------------------------------------

const microSuite = {
    name: 'micro',
    run: Effect.fnUntraced(function* ({ mode }: Pick<Context, 'mode'>) {
        const options = { config: fileURLToPath(import.meta.resolve('#/vitest.config')), watch: false, benchmarkOnly: true, benchmark: { retainSamples: true }, coverage: { enabled: false }, ...(mode === 'smoke' && { env: { BENCH_SMOKE: '1' } }) };
        const vitest = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => createVitest(options), catch: NxError.from({ _tag: 'Refused', detail: 'could not start isolated Vitest benchmark runner' }, 'micro') }), (instance) => Effect.promise(() => instance.close()));
        const { testModules, unhandledErrors } = yield* Effect.tryPromise({ try: () => vitest.start(), catch: NxError.from({ _tag: 'Refused', detail: 'microbenchmark run failed' }, 'micro') });
        yield* Effect.filterOrFail(
            Effect.succeed(testModules),
            (modules) => modules.length === 4 && modules.every((module) => module.ok() && [...module.children.allTests()].length === 1) && unhandledErrors.length === 0,
            () => NxError.of({ _tag: 'Refused', detail: 'micro requires four successful benchmark modules and no unhandled errors' }, 'micro', unhandledErrors),
        );
        const benchmarks = yield* Effect.forEach(
            testModules.flatMap((module) => [...module.children.allTests()]),
            Effect.fnUntraced(function* (test) {
                const meta = yield* Schema.decodeUnknownEffect(Meta)(test.meta());
                const tasks = yield* Effect.filterOrFail(
                    Effect.succeed(test.benchmarks().flatMap((group) => group.tasks)),
                    (measured) => measured.length === 2 && Record.size(meta.micro) === 2,
                    () => NxError.of({ _tag: 'Refused', detail: 'each micro workload must measure exactly two named regimes' }, test.fullName),
                );
                return yield* Effect.forEach(
                    tasks,
                    Effect.fnUntraced(function* (task) {
                        const payload = yield* Effect.fromOption(Record.get(meta.micro, task.name)).pipe(Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: `micro workload metadata for ${task.name}` }, 'micro')));
                        const samples = yield* Schema.decodeUnknownEffect(Suite.fields.benchmarks.value.fields.metrics.value.fields.samples)(task.latency.samples).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: `raw latency samples for ${task.name}` }, 'micro')));
                        return {
                            name: task.name,
                            digest: payload.digest,
                            metrics: {
                                latency_ns: { samples: Array.map(samples, (ms) => ms * 1e6), unit: 'ns', budget: 'latency' as const },
                                churn_bytes_per_op: { samples: Array.map(payload.heap, ({ churnBytesPerOp }) => churnBytesPerOp), unit: 'bytes', budget: 'ceiling' as const },
                                retained_bytes_per_op: { samples: Array.map(payload.heap, ({ retainedBytesPerOp }) => retainedBytesPerOp), unit: 'bytes', budget: 'ceiling' as const },
                                external_and_array_buffer_bytes: { samples: Array.map(payload.heap, ({ externalAndArrayBufferBytes }) => externalAndArrayBufferBytes), unit: 'bytes', budget: 'ceiling' as const },
                                retained_array_buffer_bytes: { samples: Array.map(payload.heap, ({ retainedArrayBufferBytes }) => retainedArrayBufferBytes), unit: 'bytes', budget: 'ceiling' as const },
                            },
                        };
                    }),
                );
            }),
        );
        return { benchmarks: benchmarks.flat(), details: { modules: testModules.map(({ relativeModuleId }) => relativeModuleId) } };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { microSuite };
