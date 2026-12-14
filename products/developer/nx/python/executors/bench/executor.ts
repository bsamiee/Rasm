import { join, resolve } from 'node:path';
import { platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Pytest } from '@rasm/benchmark/pytest';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, FileSystem, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_ENVIRONMENT = { PYTHONHASHSEED: '0', OMP_NUM_THREADS: '1', OPENBLAS_NUM_THREADS: '1', VECLIB_MAXIMUM_THREADS: '1' } as const;
const TIMED_ARGS = ['--benchmark-only', '--benchmark-save-data', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-confidence=0.99', '--benchmark-min-rounds=12'] as const;
const MODE_ARGS = {
    smoke: () => ['--benchmark-disable'],
    memory: () => ['--benchmark-disable', '-m', 'limit_memory or limit_leaks or limit_leaked_objects', ...(platform === 'win32' ? [] : ['--memray', '--trace-python-allocators'])],
    bench: (jsonFile: string) => [...TIMED_ARGS, '--benchmark-json', jsonFile],
    paired: (jsonFile: string) => [...TIMED_ARGS, '--benchmark-json', jsonFile],
} as const;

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
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where pytest-benchmark JSON output is written' }),
        suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Baseline suite name, defaulting to the Nx project name' }),
        mode: executor.defaulted(Schema.Literals(['bench', 'paired', 'smoke', 'memory']), 'bench', 'Execution mode: canonical timed bench, ABBA paired comparison, smoke dry-run, or pytest-memray memory gate'),
        baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures as its base'),
        ...BenchGate.options({ alpha: 0.002, minDeltaRatio: 0.05, noiseFloorNs: 500, tailRatio: 0.1, allocTolerance: 0.05 }),
    }).annotate({ description: 'Runs pytest-benchmark with raw sample export, deterministic thread pinning, paired, memory, and smoke modes, and statistical regression gating' }),
    function* ({ cwd, uvArgs, targets, cacheDir, timeoutPlugin, env, outputDir, suite, mode, baseRef, __unparsed__: words, dryRun, ...gating }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const suiteName = suite ?? project.name;
        const outFolder = resolve(root, outputDir);
        const outFile = join(outFolder, `${suiteName}.json`);
        const plugins = ['-p', 'no:randomly', ...(timeoutPlugin ? ['-p', 'timeout', '--timeout=0'] : ['-p', 'no:timeout']), '-p', 'benchmark', '--benchmark-storage', outFolder, ...(platform === 'win32' ? [] : ['-p', 'no:memray', '-p', 'pytest_memray.plugin'])];
        yield* mode === 'paired' && Array.isReadonlyArrayNonEmpty(words) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'paired timing requires complete benchmark coverage without forwarded arguments', findings: words }, suiteName)) : Effect.void;
        const gate = yield* BenchGate.open({ root, project: project.data.root, ecosystem: 'python', suite: suiteName, diagnostic: mode !== 'bench', words, artifact: join(outFolder, `${suiteName}.suite.json`), ...gating });
        const runPytest = (workspaceRoot: string, jsonFile: string) => {
            const command = Array.appendAll(uvArgs, ['pytest', ...plugins, '-o', mode === 'memory' ? 'python_files=bench_*.py test_mem_*.py' : 'python_files=bench_*.py', ...MODE_ARGS[mode](jsonFile), ...targets, ...Array.fromNullishOr(cacheDir).flatMap((dir) => ['-o', `cache_dir=${resolve(workspaceRoot, dir)}`])]);
            return executor.Command.run({ command, cwd }, { root: workspaceRoot, cwd, dryRun, __unparsed__: words, env: { ...BENCHMARK_ENVIRONMENT, ...env } });
        };
        const measure = (workspaceRoot: string, jsonFile: string) =>
            fs.remove(jsonFile, { force: true }).pipe(
                Effect.andThen(runPytest(workspaceRoot, jsonFile)),
                Effect.andThen(fs.readFileString(jsonFile).pipe(Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: jsonFile }, suiteName, cause))))),
                Effect.flatMap((text) => Pytest.decode(text, suiteName, jsonFile)),
            );
        const runOnce = () => runPytest(root, outFile);
        const runMode = {
            paired: () => BenchGate.base({ root, ref: baseRef }).pipe(Effect.flatMap(({ sha, tree }) => gate.paired({ base: (index) => measure(tree, join(outFolder, `${suiteName}.base-${index}.json`)), head: (index) => measure(root, join(outFolder, `${suiteName}.head-${index}.json`)), baseCommit: sha }))),
            bench: () => gate.measure(() => measure(root, outFile)),
            smoke: runOnce,
            memory: runOnce,
        }[mode];
        yield* (dryRun ? runOnce : runMode)();
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
