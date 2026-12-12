import { fileURLToPath } from 'node:url';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { Array, Effect, Record, Schema, Struct } from 'effect';
import { createVitest } from 'vitest/node';
import type { Context } from '#/context';

// --- [MODELS] --------------------------------------------------------------------------

const Meta = Schema.Struct({ metrics: Suite.fields.benchmarks.value.fields.metrics, digests: Schema.Record(Schema.String, Schema.String) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const microSuite = {
    name: 'micro',
    run: Effect.fnUntraced(function* ({ mode }: Pick<Context, 'mode'>) {
        const options = { config: fileURLToPath(import.meta.resolve('#/vitest.config')), watch: false, benchmarkOnly: true, benchmark: { retainSamples: true }, coverage: { enabled: false }, ...(mode === 'smoke' && { env: { BENCH_SMOKE: '1' } }) };
        const vitest = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => createVitest(options), catch: NxError.from({ _tag: 'Refused', detail: 'could not start isolated Vitest benchmark runner' }, 'micro') }), (instance) => Effect.promise(() => instance.close()));
        const configured = yield* Effect.tryPromise({ try: () => vitest.globTestSpecifications(), catch: NxError.from({ _tag: 'Refused', detail: 'could not list configured benchmark files' }, 'micro') });
        const { testModules, unhandledErrors } = yield* Effect.tryPromise({ try: () => vitest.start(), catch: NxError.from({ _tag: 'Refused', detail: 'microbenchmark run failed' }, 'micro') });
        const measured = testModules.filter((module) => module.ok() && [...module.children.allTests()].length > 0);
        const unmeasured = Array.difference(configured.map(Struct.get('moduleId')), measured.map(Struct.get('moduleId')));
        if (configured.length === 0 || unmeasured.length > 0 || unhandledErrors.length > 0) {
            return yield* NxError.of({ _tag: 'Refused', detail: 'every configured micro benchmark file must finish with a measured test and no unhandled error', ...(Array.isReadonlyArrayNonEmpty(unmeasured) && { findings: unmeasured }) }, 'micro', unhandledErrors);
        }
        const benchmarks = yield* Effect.forEach(
            measured.flatMap((module) => [...module.children.allTests()]),
            Effect.fnUntraced(function* (test) {
                const meta = yield* Schema.decodeUnknownEffect(Meta)(test.meta());
                return yield* Effect.forEach(
                    test.benchmarks().flatMap((group) => group.tasks),
                    Effect.fnUntraced(function* ({ name, latency }) {
                        const digest = yield* Effect.fromOption(Record.get(meta.digests, name), () => NxError.of({ _tag: 'Missing', expected: `output digest of ${name}` }, 'micro'));
                        const samples = yield* Schema.decodeUnknownEffect(Suite.fields.benchmarks.value.fields.metrics.value.fields.samples)(latency.samples).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: `raw latency samples for ${name}` }, 'micro')));
                        const owned = Record.filter(meta.metrics, (_, key) => key.startsWith(`${name}/`));
                        return { name, digest, metrics: { latency_ns: { samples: Array.map(samples, (ms) => ms * 1e6), unit: 'ns', budget: 'latency' as const }, ...Record.mapKeys(owned, (key) => key.slice(name.length + 1)) } };
                    }),
                );
            }),
        );
        return { benchmarks: benchmarks.flat(), details: { modules: measured.map(Struct.get('relativeModuleId')) } };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { microSuite };
