import { basename, join } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { decodeGoogleBenchmark } from '#/executors/bench/decode';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBench = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(CMakeTree.PresetStep).annotate({ description: 'Configure presets (and optional cmake --build arguments) run before benchmarking' }),
        executables: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Built benchmark executable paths relative to the workspace root' }),
        outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where benchmark JSON outputs are written' }),
        baselinesDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root holding committed baseline JSON files' }),
        ledgerPath: executor.defaulted(Schema.NonEmptyString, 'tests/benchmarks/ledger/decision.tsv', 'TSV ledger file relative to the workspace root recording benchmark comparisons'),
        repetitions: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 10, 'Number of interleaved Google Benchmark repetitions per run'),
        minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.25, 'Minimum warmup duration in seconds passed via --benchmark_min_warmup_time'),
        alpha: executor.defaulted(Policy.fields.alpha, 0.05, 'Two-sided Mann-Whitney U-test significance level'),
        minDeltaRatio: executor.defaulted(Policy.fields.minDeltaRatio, 0.05, 'Minimum relative median regression ratio for timing metrics'),
        instructionMinDeltaRatio: executor.defaulted(Schema.requiredKey(Policy.fields.instructionMinDeltaRatio), 0.01, 'Minimum relative median regression ratio for retired instruction metrics'),
        noiseFloorNs: executor.defaulted(Policy.fields.noiseFloorNs, 50, 'Absolute nanosecond noise floor below which latency shifts are ignored'),
        tailRatio: executor.defaulted(Policy.fields.tailRatio, 0.1, 'Maximum tolerated P90 tail latency regression ratio'),
        allocTolerance: executor.defaulted(Policy.fields.allocTolerance, 0, 'Relative ceiling tolerance for allocation metrics'),
        allocToleranceBytes: executor.defaulted(Policy.fields.allocToleranceBytes, 0, 'Absolute byte ceiling tolerance for allocation metrics'),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates'),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs Google Benchmark dry-run verification without baseline gating or updates'),
    }).annotate({
        description: 'Builds and runs Release Google Benchmark executables with Mann-Whitney U-test and direction-aware floor-guard regression gating',
    }),
    function* ({ tree, presets, executables, outputDir, baselinesDir, ledgerPath, repetitions, minWarmupTime, alpha, minDeltaRatio, instructionMinDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes, updateBaseline, forceBaselineReset, smoke, __unparsed__: words }, context) {
        const cwd = join(context.root, tree);
        const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
        const filtered = words.some((word) => /^--benchmark_filter(?:=|$)/u.test(word));
        yield* NxError.of({ _tag: 'Refused', detail: 'cannot update benchmark baseline during a partial --benchmark_filter run' }, context.project.name).pipe(Effect.when(Effect.succeed(!smoke && updateBaseline && filtered)));
        yield* NxError.of({ _tag: 'Refused', detail: 'cannot update benchmark baseline during a smoke run' }, context.project.name).pipe(Effect.when(Effect.succeed(smoke && updateBaseline)));
        yield* NxError.of({ _tag: 'Missing', expected: 'baselinesDir for baseline updates' }, context.project.name).pipe(Effect.when(Effect.succeed(updateBaseline && baselinesDir === undefined)));
        yield* Effect.forEach(
            presets,
            Effect.fnUntraced(function* ({ configure, build }) {
                const { targets } = yield* new CMakeTree({ workspaceRoot: context.root, tree }).configure(context.project.data.root, configure, []);
                yield* Effect.forEach(Array.fromNullishOr(build), (held) => Effect.flatMap(targets, (names) => run(['cmake', '--build', ...held, '--target', ...names], { cwd, ...stdio })));
            }),
            { discard: true },
        );
        const fs = yield* FileSystem.FileSystem;
        const outFolder = join(context.root, outputDir);
        const policy = new Policy({ alpha, minDeltaRatio, instructionMinDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes });
        yield* fs.makeDirectory(outFolder, { recursive: true });
        yield* Effect.forEach(
            executables,
            Effect.fnUntraced(function* (executable: string) {
                const name = basename(executable).replace(/\.exe$/iu, '');
                const outFile = join(outFolder, `${name}.json`);
                const benchFlags = smoke ? ['--benchmark_dry_run=true'] : ['--benchmark_dry_run=false', `--benchmark_repetitions=${repetitions}`, '--benchmark_enable_random_interleaving=true', `--benchmark_min_warmup_time=${minWarmupTime}`];
                yield* fs.remove(outFile, { force: true });
                yield* run([join(context.root, executable), ...words, ...benchFlags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: context.root, ...stdio });
                const candidate = yield* decodeGoogleBenchmark(yield* fs.readFileString(outFile), name, outFile);
                yield* Array.match(
                    candidate.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`),
                    {
                        onEmpty: Option.none<NxError>,
                        onNonEmpty: (findings) => Option.some(NxError.of({ _tag: 'Refused', detail: 'benchmark reported execution errors', findings }, name)),
                    },
                ).pipe(Effect.transposeOption);
                yield* Effect.filterOrFail(Effect.succeed(candidate.benchmarks), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'benchmark iteration entries' }, name));
                const baselineDir = smoke ? undefined : baselinesDir;
                yield* Option.fromUndefinedOr(baselineDir).pipe(
                    Option.map((dir) => BenchGate.run({ root: context.root, policy, baselineFile: Suite.resolvePath({ directory: join(context.root, dir), suite: name }), candidate, ledgerPath, updateBaseline, forceBaselineReset })),
                    Effect.transposeOption,
                );
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
