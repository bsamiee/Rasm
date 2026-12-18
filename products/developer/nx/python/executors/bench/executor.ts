import { join, resolve } from 'node:path';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Pytest } from '@rasm/benchmark/pytest';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Match, Schema } from 'effect';
import { getBaseRef } from 'nx/src/utils/command-line-utils';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_ENVIRONMENT = { PYTHONHASHSEED: '0', OMP_NUM_THREADS: '1', OPENBLAS_NUM_THREADS: '1', VECLIB_MAXIMUM_THREADS: '1' } as const;
const TIMED = ['--benchmark-only', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-min-rounds=12'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        cwd: executor.cwd,
        uvArgs: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Locked uv run prefix arguments up to pytest' }),
        targets: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Target directories relative to cwd holding benchmark suites' }),
        cacheDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Pytest cache directory relative to the workspace root' }),
        timeoutPlugin: executor.defaulted(Schema.Boolean, false, 'Keep registered pytest-timeout ini options and set the native timeout to zero when the project config declares a deadline'),
        dryRun: executor.dryRun,
        env: executor.env,
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where the report of the run is written' }),
        suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Suite name of the report, defaulting to the Nx project name' }),
        smoke: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Runs every benchmark of the workspace once and reports it with no comparison' }),
        base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD the comparison measures as its base, defaulting to the nx.json base' }),
        ...BenchGate.options({ alpha: 0.002, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs pytest-benchmark suites of the workspace and of its merge base in interleaved rounds under deterministic thread pinning and judges every metric statistically, or runs the workspace once alone' }),
    function* ({ cwd, uvArgs, targets, cacheDir, timeoutPlugin, env, outputDir, suite, smoke, base, __unparsed__: words, dryRun, ...thresholds }, context) {
        const { root, project, nxJsonConfiguration } = context;
        const fs = yield* FileSystem.FileSystem;
        const suiteName = suite ?? project.name;
        const rounds = yield* fs.makeTempDirectoryScoped({ prefix: 'pytest-benchmark-' });
        const pytest = (tree: string, sampling: readonly string[]) =>
            executor.Command.run(
                {
                    command: Array.appendAll(uvArgs, [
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
                        ...sampling,
                        ...targets,
                        ...Array.fromNullishOr(cacheDir).flatMap((dir) => ['-o', `cache_dir=${resolve(tree, dir)}`]),
                    ]),
                    cwd,
                },
                { root: tree, cwd, dryRun, __unparsed__: words, env: { ...BENCHMARK_ENVIRONMENT, ...env } },
            );
        const timing = (json: string) => [...TIMED, '--benchmark-json', json];
        const measure = (tree: string, round: string) => {
            const json = join(rounds, `${round}.json`);
            return pytest(tree, timing(json)).pipe(
                Effect.andThen(fs.readFileString(json).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: json }, suiteName, cause))))),
                Effect.flatMap((text) => Pytest.decode(text, suiteName, json)),
            );
        };
        const compare = Effect.gen(function* () {
            const gate = yield* BenchGate.open({ ecosystem: 'python', suite: suiteName, artifact: join(resolve(root, outputDir), `${suiteName}.suite.json`), ...thresholds });
            const { sha, tree } = yield* BenchGate.base({ root, ref: base ?? getBaseRef(nxJsonConfiguration), prepare: NxWorkspace.restore(context) });
            return yield* gate.paired({ base: (index) => measure(tree, `base-${index}`), head: (index) => measure(root, `head-${index}`), baseCommit: sha });
        });
        yield* Match.value({ smoke: smoke === true, dryRun }).pipe(
            Match.when({ smoke: true }, () => pytest(root, ['--benchmark-disable'])),
            Match.when({ dryRun: true }, () => pytest(root, timing(join(rounds, 'head.json')))),
            Match.orElse(() => compare),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
