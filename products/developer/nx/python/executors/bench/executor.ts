import { join, resolve } from 'node:path';
import process from 'node:process';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import { PytestBenchmark } from '@rasm/benchmark/pytest-benchmark';
import { executor } from '@rasm/nx/executor';
import { ExecutorCommand } from '@rasm/nx/executor-command';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, type Record, Schema } from 'effect';
import { UvEnvironment } from '#/environment';

// --- [VALUES] --------------------------------------------------------------------------

const BENCHMARK_ENVIRONMENT = { PYTHONHASHSEED: '0', OMP_NUM_THREADS: '1', OPENBLAS_NUM_THREADS: '1', VECLIB_MAXIMUM_THREADS: '1' } as const;
const BENCHMARK_FLAGS = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=12'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = benchmarkExecutor(
    {
        description: 'Runs pytest-benchmark suites of the workspace and of its merge base in interleaved rounds under deterministic thread pinning and judges every metric statistically',
        options: {
            ...UvEnvironment.fields,
            targets: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Folders holding benchmark suites, relative to the uv workspace' }),
            cacheDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Pytest cache directory relative to the workspace root' }),
            timeoutPlugin: executor.defaulted(Schema.Boolean, false, 'Keep registered pytest-timeout ini options and set the native timeout to zero when the project config declares a deadline'),
            env: executor.env,
        },
        thresholds: { alpha: 0.002 },
    },
    ({ project, selection, environment: kept, compiled, locked, targets, cacheDir, timeoutPlugin, env, __unparsed__: words }) => {
        const selected = { project, selection, environment: kept, compiled, locked };
        const prepare = Effect.fnUntraced(function* ({ root, environment }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }) {
            const variables = { ...environment, ...BENCHMARK_ENVIRONMENT, ...env };
            yield* UvEnvironment.sync(selected, { root, env: variables, stdio: 'inherit' });
            const uv = UvEnvironment.runCommand(selected, project, { ...process.env, ...variables });
            return ({ folder }: { readonly folder: string }) => {
                const report = join(folder, 'benchmark.json');
                const command = Array.appendAll(uv.command, [
                    'pytest',
                    '-p',
                    'no:randomly',
                    ...(timeoutPlugin ? ['-p', 'timeout', '--timeout=0'] : ['-p', 'no:timeout']),
                    '-p',
                    'benchmark',
                    '-o',
                    'python_files=bench_*.py',
                    '--benchmark-storage',
                    folder,
                    ...BENCHMARK_FLAGS,
                    '--benchmark-json',
                    report,
                    ...targets,
                    ...Array.fromNullishOr(cacheDir).flatMap((at) => ['-o', `cache_dir=${resolve(root, at)}`]),
                ]);
                return Effect.andThen(ExecutorCommand.run({ command, cwd: project }, { root, cwd: project, __unparsed__: words, env: { ...variables, ...uv.env } }), NxWorkspace.decodeFile(PytestBenchmark, report));
            };
        });
        return Effect.succeed({ ecosystem: 'python', prepare });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
