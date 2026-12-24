import { join, resolve } from 'node:path';
import process from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Pytest } from '@rasm/benchmark/pytest';
import { checkouts } from '@rasm/nx/checkouts';
import { ExecutorCommand } from '@rasm/nx/command';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, FileSystem, Schema } from 'effect';
import { Environment } from '#/environment';

// --- [VALUES] --------------------------------------------------------------------------

const BENCHMARK_ENVIRONMENT = { PYTHONHASHSEED: '0', OMP_NUM_THREADS: '1', OPENBLAS_NUM_THREADS: '1', VECLIB_MAXIMUM_THREADS: '1' } as const;
const TIMED = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=12'] as const;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        ...Environment.fields,
        targets: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Folders holding benchmark suites, relative to the uv workspace' }),
        cacheDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Pytest cache directory relative to the workspace root' }),
        timeoutPlugin: executor.defaulted(Schema.Boolean, false, 'Keep registered pytest-timeout ini options and set the native timeout to zero when the project config declares a deadline'),
        env: executor.env,
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where the report of the run is written' }),
        suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Suite name of the report, defaulting to the Nx project name' }),
        ...checkouts.options,
        ...BenchGate.options({ alpha: 0.002, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs pytest-benchmark suites of the workspace and of its merge base in interleaved rounds under deterministic thread pinning and judges every metric statistically' }),
    function* ({ project: cwd, selection, environment: kept, compiled, locked, targets, cacheDir, timeoutPlugin, env, outputDir, suite, base, __unparsed__: words, ...thresholds }, context) {
        const { root, project } = context;
        const fs = yield* FileSystem.FileSystem;
        const suiteName = suite ?? project.name;
        const selected = { project: cwd, selection, environment: kept, compiled, locked };
        const [rounds, gate, trees] = yield* Effect.all([fs.makeTempDirectoryScoped({ prefix: 'pytest-benchmark-' }), BenchGate.open({ ecosystem: 'python', suite: suiteName, artifact: join(resolve(root, outputDir), `${suiteName}.suite.json`), ...thresholds }), checkouts(context, { base })], {
            concurrency: 'unbounded',
        });
        yield* Effect.forEach([trees.base, trees.head], ({ root: tree, environment }) => Environment.sync(selected, { root: tree, env: { ...environment, ...BENCHMARK_ENVIRONMENT, ...env }, stdio: 'inherit' }), { concurrency: 'unbounded', discard: true });
        yield* gate.paired({
            ...trees,
            measure: ({ root: tree, environment }, label) => {
                const json = join(rounds, `${label}.json`);
                const treeEnv = { ...environment, ...BENCHMARK_ENVIRONMENT, ...env };
                const uv = Environment.run(selected, cwd, { ...process.env, ...treeEnv });
                return ExecutorCommand.run(
                    {
                        command: Array.appendAll(uv.command, [
                            'pytest',
                            '-p',
                            'no:randomly',
                            ...(timeoutPlugin ? ['-p', 'timeout', '--timeout=0'] : ['-p', 'no:timeout']),
                            '-p',
                            'benchmark',
                            '-o',
                            'python_files=bench_*.py',
                            '--benchmark-storage',
                            rounds,
                            ...TIMED,
                            '--benchmark-json',
                            json,
                            ...targets,
                            ...Array.fromNullishOr(cacheDir).flatMap((dir) => ['-o', `cache_dir=${resolve(tree, dir)}`]),
                        ]),
                        cwd,
                    },
                    { root: tree, cwd, __unparsed__: words, env: { ...treeEnv, ...uv.env } },
                ).pipe(
                    Effect.andThen(fs.readFileString(json).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: json }, suiteName, cause))))),
                    Effect.flatMap((text) => Pytest.decode(text, suiteName, json)),
                );
            },
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
