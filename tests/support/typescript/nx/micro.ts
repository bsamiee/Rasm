import { createHash } from 'node:crypto';
import { env } from 'node:process';
import { HeapProfiler } from '@rasm/nx/benchmark/heap';
import { Sample } from '@rasm/nx/benchmark/sample';
import { Array, Effect, Formatter, MutableRef, Option, Record, Schema } from 'effect';
import type { TestContext } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Regime<A> = { readonly name: string; readonly operation: () => A | Promise<A>; readonly verify: (result: A) => string };

// --- [MODELS] --------------------------------------------------------------------------

const Samples = Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)));
const Metadata = Schema.Record(Schema.String, Schema.Struct({ digest: Schema.NonEmptyString, heap: Schema.NonEmptyArray(HeapProfiler) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const smoke = () => env['BENCH_SMOKE'] === '1';

// --- [EXPORTS] -------------------------------------------------------------------------

const Micro = {
    run: Effect.fnUntraced(function* <A>({ bench, task, expect }: TestContext, regimes: readonly [Regime<A>, Regime<A>]) {
        const register = ({ name, operation, verify }: (typeof regimes)[number]) => {
            const observed = MutableRef.make(Option.none<A>());
            return {
                name,
                operation,
                verify: () => observed.pipe(MutableRef.get, Option.getOrThrow, verify),
                registration: bench(name, async () => {
                    MutableRef.set(observed, Option.some(await operation()));
                }),
            };
        };
        const registered = [register(regimes[0]), register(regimes[1])] as const;
        const [easy, hard] = registered;
        const results = yield* Effect.promise(() => bench.compare(easy.registration, hard.registration, smoke() ? { time: 0, iterations: 1, warmup: false } : { time: 50, iterations: 12, warmup: true, warmupTime: 20, warmupIterations: 3 }));
        const samples = (name: string) => {
            const result = results.get(name);
            expect(result.timestampProviderName).toBe('hrtimeNow');
            return Schema.decodeUnknownEffect(Samples)(result.latency.samples).pipe(Effect.map((values) => Sample.of(values)));
        };
        const [small, large] = yield* Effect.all([samples(easy.name), samples(hard.name)]);
        const comparison = small.compare(large);
        expect(smoke() || (comparison.pValue < 0.01 && comparison.shift > 0 && comparison.candidateMedian >= comparison.baselineMedian * 2), Formatter.formatJson(comparison)).toBe(true);
        const metadata = yield* Effect.forEach(registered, ({ name, operation, verify }) =>
            Effect.forEach(
                Array.makeBy(smoke() ? 1 : 3, (index) => index),
                () => HeapProfiler.measure({ before: Effect.void, run: Effect.promise(() => Promise.resolve(operation())), after: Effect.void }, 1),
            ).pipe(Effect.map((heap) => [name, { digest: verify(), heap }] as const)),
        );
        const micro = yield* Schema.decodeEffect(Metadata)(Record.fromEntries(metadata));
        Object.assign(task.meta, { micro });
    }, Effect.runPromise),
    digest: (value: unknown) => createHash('sha256').update(Formatter.formatJson(value)).digest('hex'),
    Metadata,
};

export { Micro };
