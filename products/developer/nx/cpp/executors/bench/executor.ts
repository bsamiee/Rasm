import { basename, join } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { decodeGoogleBenchmark } from '#/executors/bench/decode';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBench = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(CMakeTree.PresetStep).annotate({ description: 'Configure presets (and optional cmake --build arguments) run before benchmarking' }),
        executables: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Built benchmark executable paths relative to the workspace root' }),
        outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where benchmark JSON outputs are written' }),
        repetitions: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 10, 'Number of interleaved Google Benchmark repetitions per run'),
        minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.25, 'Minimum warmup duration in seconds passed via --benchmark_min_warmup_time'),
        ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 50, tailRatio: 0.1 }),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs Google Benchmark dry-run verification without baseline gating or updates'),
    }).annotate({
        description: 'Builds and runs Release Google Benchmark executables with Mann-Whitney U-test and direction-aware floor-guard regression gating',
    }),
    function* ({ tree, presets, executables, outputDir, repetitions, minWarmupTime, smoke, __unparsed__: words, ...gating }, { root, project }) {
        const cwd = join(root, tree);
        const stdio = { stdout: 'inherit', stderr: 'inherit' } as const;
        const suites = yield* Effect.forEach(
            executables,
            Effect.fnUntraced(function* (executable) {
                const suite = basename(executable).replace(/\.exe$/iu, '');
                const gate = yield* BenchGate.open({ root, ecosystem: 'cpp', suite, diagnostic: smoke, words, ...gating });
                return { executable: join(root, executable), suite, gate };
            }),
        );
        const source = new CMakeTree({ workspaceRoot: root, tree });
        yield* source.exclusive(
            Effect.forEach(
                presets,
                Effect.fnUntraced(function* ({ configure, build }) {
                    const { targets } = yield* source.configure(project.data.root, configure, []);
                    yield* Effect.forEach(Array.fromNullishOr(build), (held) => Effect.flatMap(targets, (names) => run(['cmake', '--build', ...held, '--target', ...names], { cwd, ...stdio })));
                }),
                { discard: true },
            ),
        );
        const fs = yield* FileSystem.FileSystem;
        const outFolder = join(root, outputDir);
        yield* fs.makeDirectory(outFolder, { recursive: true });
        yield* Effect.forEach(
            suites,
            Effect.fnUntraced(function* ({ executable, suite, gate }) {
                const outFile = join(outFolder, `${suite}.json`);
                const benchFlags = smoke ? ['--benchmark_dry_run=true'] : ['--benchmark_dry_run=false', `--benchmark_repetitions=${repetitions}`, '--benchmark_enable_random_interleaving=true', `--benchmark_min_warmup_time=${minWarmupTime}`];
                yield* fs.remove(outFile, { force: true });
                yield* run([executable, ...words, ...benchFlags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: root, ...stdio });
                yield* decodeGoogleBenchmark(yield* fs.readFileString(outFile), suite, outFile).pipe(Effect.flatMap(gate.check));
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
