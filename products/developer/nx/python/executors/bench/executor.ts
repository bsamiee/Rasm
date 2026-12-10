import { join, resolve } from 'node:path';
import { platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Pytest } from '@rasm/nx/benchmark/pytest';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, FileSystem, Option, Schema } from 'effect';
import { BENCHMARK_ENVIRONMENT } from '#/benchmark-environment';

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
        baselinesDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root holding committed baseline JSON files' }),
        suite: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Baseline suite name, defaulting to the Nx project name' }),
        mode: executor.defaulted(Schema.Literals(['bench', 'smoke', 'memory']), 'bench', 'Execution mode: canonical timed bench, smoke dry-run, or pytest-memray memory gate'),
        ledgerPath: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional TSV ledger file relative to the workspace root recording benchmark comparisons' }),
        alpha: executor.defaulted(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.002, 'Two-sided Mann-Whitney U-test significance level'),
        minDeltaRatio: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Minimum relative median regression ratio for timing metrics'),
        noiseFloorNs: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 500, 'Absolute nanosecond noise floor below which latency shifts are ignored'),
        tailRatio: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.1, 'Maximum tolerated P90 tail latency regression ratio'),
        allocTolerance: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Relative ceiling tolerance for allocation metrics'),
        allocToleranceBytes: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0, 'Absolute byte ceiling tolerance for allocation metrics'),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates'),
    }).annotate({ description: 'Runs pytest-benchmark with raw sample export, deterministic thread pinning, memory and smoke modes, and statistical floor-guard gating' }),
    function* ({ cwd, uvArgs, targets, cacheDir, timeoutPlugin, env, outputDir, baselinesDir, suite, mode, ledgerPath, updateBaseline, forceBaselineReset, __unparsed__: words, dryRun, ...thresholds }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const suiteName = suite ?? project.name;
        const outFolder = resolve(root, outputDir);
        const outFile = join(outFolder, `${suiteName}.json`);
        yield* NxError.of({ _tag: 'Refused', detail: 'cannot update benchmark baseline during a partial filtered pytest-benchmark run' }, suiteName).pipe(Effect.when(Effect.succeed(updateBaseline && (mode !== 'bench' || Array.isReadonlyArrayNonEmpty(words)))));
        yield* NxError.of({ _tag: 'Missing', expected: 'baselinesDir for baseline updates' }, suiteName).pipe(Effect.when(Effect.succeed(updateBaseline && baselinesDir === undefined)));
        const modes = {
            bench: ['--benchmark-only', '--benchmark-save-data', '--benchmark-warmup=on', '--benchmark-disable-gc', '--benchmark-precision=0.02', '--benchmark-confidence=0.99', '--benchmark-min-rounds=12', '--benchmark-storage', outFolder, '--benchmark-json', outFile],
            smoke: ['--benchmark-disable', '--benchmark-storage', outFolder],
            memory: ['--benchmark-disable', '-m', 'limit_memory or limit_leaks', ...(platform === 'win32' ? [] : ['--memray', '--trace-python-allocators'])],
        };
        yield* Effect.when(fs.makeDirectory(outFolder, { recursive: true }), Effect.succeed(!dryRun && mode !== 'memory'));
        yield* Effect.when(fs.remove(outFile, { force: true }), Effect.succeed(!dryRun && mode === 'bench'));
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
                    '-p',
                    'rasm_bench',
                    ...(platform === 'win32' ? [] : ['-p', 'memray']),
                    '-o',
                    mode === 'memory' ? 'python_files=bench_*.py test_mem_*.py' : 'python_files=bench_*.py',
                    ...modes[mode],
                    ...targets,
                    ...Array.fromNullishOr(cacheDir).flatMap((dir) => ['-o', `cache_dir=${resolve(root, dir)}`]),
                ],
                cwd,
            },
            { root, cwd, dryRun, __unparsed__: words, env: { ...env, ...BENCHMARK_ENVIRONMENT } },
        );
        yield* Effect.when(
            Effect.gen(function* () {
                const candidate = yield* fs.readFileString(outFile).pipe(
                    Effect.catchReason('PlatformError', 'NotFound', (cause) => Effect.fail(NxError.of({ _tag: 'Missing', expected: outFile }, suiteName, cause))),
                    Effect.flatMap((text) => Pytest.decode(text, suiteName, outFile)),
                );
                const policy = new Policy(thresholds);
                yield* Option.fromUndefinedOr(baselinesDir).pipe(
                    Option.map((dir) => BenchGate.run({ root, policy, baselineFile: Suite.resolvePath({ directory: resolve(root, dir), suite: suiteName }), candidate, ledgerPath, updateBaseline, forceBaselineReset })),
                    Effect.transposeOption,
                );
            }),
            Effect.succeed(!dryRun && mode === 'bench'),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
