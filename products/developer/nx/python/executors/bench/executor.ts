import { join, resolve } from 'node:path';
import { platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Pytest } from '@rasm/nx/benchmark/pytest';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, FileSystem, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_ENVIRONMENT = {
    PYTHONHASHSEED: '0',
    OMP_NUM_THREADS: '1',
    OPENBLAS_NUM_THREADS: '1',
    VECLIB_MAXIMUM_THREADS: '1',
    OIIO_THREADS: '1',
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        cwd: executor.cwd,
        uvArgs: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Locked uv run prefix arguments up to pytest' }),
        targets: Schema.NonEmptyArray(Schema.NonEmptyString).annotate({ description: 'Target directories relative to cwd holding benchmark suites' }),
        cacheDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Pytest cache directory relative to the workspace root' }),
        timeoutPlugin: executor.defaulted(Schema.Boolean, false, 'Keep registered pytest-timeout ini options and set the native timeout to zero when the project config declares a deadline'),
        plugins: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'Pytest plugins loaded beside pytest-benchmark'),
        dryRun: executor.dryRun,
        env: executor.env,
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where pytest-benchmark JSON output is written' }),
        suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Baseline suite name, defaulting to the Nx project name' }),
        mode: executor.defaulted(Schema.Literals(['bench', 'smoke', 'memory']), 'bench', 'Execution mode: canonical timed bench, smoke dry-run, or pytest-memray memory gate'),
        ...BenchGate.options({ alpha: 0.002, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs pytest-benchmark with raw sample export, deterministic thread pinning, memory and smoke modes, and statistical floor-guard gating' }),
    function* ({ cwd, uvArgs, targets, cacheDir, timeoutPlugin, plugins, env, outputDir, suite, mode, __unparsed__: words, dryRun, ...gating }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const suiteName = suite ?? project.name;
        const outFolder = resolve(root, outputDir);
        const outFile = join(outFolder, `${suiteName}.json`);
        const gate = yield* BenchGate.open({ root, ecosystem: 'python', suite: suiteName, diagnostic: mode !== 'bench', words, ...gating });
        const ready = fs.makeDirectory(outFolder, { recursive: true });
        const modes = {
            bench: {
                files: 'python_files=bench_*.py',
                args: ['--benchmark-only', '--benchmark-save-data', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-confidence=0.99', '--benchmark-min-rounds=12', '--benchmark-storage', outFolder, '--benchmark-json', outFile],
                prepare: ready.pipe(Effect.andThen(fs.remove(outFile, { force: true }))),
                settle: fs.readFileString(outFile).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: outFile }, suiteName, cause))),
                    Effect.flatMap((text) => Pytest.decode(text, suiteName, outFile)),
                    Effect.flatMap(gate.check),
                ),
            },
            smoke: { files: 'python_files=bench_*.py', args: ['--benchmark-disable', '--benchmark-storage', outFolder], prepare: ready, settle: Effect.void },
            memory: {
                files: 'python_files=bench_*.py test_mem_*.py',
                args: ['--benchmark-disable', '-m', 'limit_memory or limit_leaks', ...(platform === 'win32' ? [] : ['--memray', '--trace-python-allocators'])],
                prepare: Effect.void,
                settle: Effect.void,
            },
        };
        const { files, args, prepare, settle } = modes[mode];
        yield* dryRun ? Effect.void : prepare;
        yield* executor.Command.run(
            {
                command: [
                    ...uvArgs,
                    'pytest',
                    '-p',
                    'no:randomly',
                    ...(timeoutPlugin ? ['-p', 'timeout', '--timeout=0'] : ['-p', 'no:timeout']),
                    '-p',
                    'benchmark',
                    ...plugins.flatMap((name) => ['-p', name]),
                    ...(platform === 'win32' ? [] : ['-p', 'memray']),
                    '-o',
                    files,
                    ...args,
                    ...targets,
                    ...Array.fromNullishOr(cacheDir).flatMap((dir) => ['-o', `cache_dir=${resolve(root, dir)}`]),
                ],
                cwd,
            },
            { root, cwd, dryRun, __unparsed__: words, env: { ...env, ...BENCHMARK_ENVIRONMENT } },
        );
        yield* dryRun ? Effect.void : settle;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
