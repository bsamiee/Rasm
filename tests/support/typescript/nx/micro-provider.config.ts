import { Cause, Effect, Match } from 'effect';
import { Bench, hrtimeNowTimestampProvider } from 'tinybench';
import type { BenchmarkProvider, BenchResult } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider = {
    run: ({ test, config, registrations, options }) =>
        Effect.gen(function* () {
            const bench = new Bench({ ...options, signal: test.context.signal, timestampProvider: hrtimeNowTimestampProvider, subtractTimerOverhead: true, retainSamples: config.retainSamples, throws: true });
            registrations.forEach(({ name, fn, fnOpts }) => {
                bench.add(name, fn, fnOpts);
            });
            yield* Effect.tryPromise({ try: () => bench.run(), catch: (cause) => new Cause.UnknownError(cause, 'Microbenchmark measurement failed') });
            return yield* Effect.forEach(bench.tasks, (task) =>
                Match.value(task.result).pipe(
                    Match.when({ state: 'completed' }, (result) => Effect.succeed({ ...result, name: task.name } satisfies BenchResult)),
                    Match.orElse(({ state }) => Effect.fail(new Cause.UnknownError(state, `Benchmark ${task.name} ended in state ${state}`))),
                ),
            );
        }).pipe(Effect.runPromise),
} satisfies BenchmarkProvider;

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
