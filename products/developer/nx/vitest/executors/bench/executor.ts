import { join } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { executor } from '@rasm/nx/executor';
import { Effect, Schema, Struct } from 'effect';
import { runExecutor } from '#/executors/run/executor';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const benchExecutor = benchmarkExecutor(
    {
        description: 'Runs Vitest 5 benchmarks in alternating merge-base and head rounds and compares the two sides with @rasm/benchmark statistics',
        options: { ...Struct.omit(runExecutor.options.fields, ['benchmark']), ecosystem: executor.withDefault(Schema.NonEmptyString, 'typescript', 'Ecosystem the report names (typescript or metadata.host such as adobe)') },
    },
    ({ config, projects, attachmentsDir, ecosystem, __unparsed__: words }, { project }) =>
        Effect.succeed({
            ecosystem,
            prepare: ({ root, environment }) =>
                Effect.succeed(({ scratch }) =>
                    runExecutor.fork({ root, words, maxWorkers: 1, config, projects, benchmark: true, ...(attachmentsDir !== undefined && { attachmentsDir }) }, { ...environment, BENCH_BATCHES: join(scratch, 'batches.json') }).pipe(
                        Effect.filterOrFail(Struct.get('success'), ({ terminalOutput }) => BenchmarkError.of({ _tag: 'Refused', detail: terminalOutput || 'Vitest benchmark failed' }, project.name)),
                        Effect.map(({ benchmarks = [], host }) => ({ benchmarks, ...(host !== undefined && { host }) })),
                    ),
                ),
        }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchExecutor };
