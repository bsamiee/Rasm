import { hash } from 'node:crypto';
import { basename, join } from 'node:path';
import { env } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Formatter, Option, Record, Schema } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { decodeGoogleBenchmark } from '#/executors/bench/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GPU_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;

// Counts repeat exactly from the second iteration on, so a warmup past first use and a few iterations settle them
const COUNTING_FLAGS = ['--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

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
        yield* Array.match(
            GPU_DIAGNOSTICS.filter((name) => !smoke && !['', '0', undefined].includes(env[name])),
            {
                onEmpty: () => Effect.void,
                onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'a measured run refuses Metal validation, capture, and HUD variables', findings }, project.name)),
            },
        );
        const source = new CMakeTree({ workspaceRoot: root, tree });
        yield* Effect.forEach(
            presets,
            Effect.fnUntraced(function* ({ configure, build }) {
                yield* source.exclusive(
                    Effect.gen(function* () {
                        const configured = yield* source.configure(project.data.root, configure, []);
                        yield* Effect.forEach(Array.fromNullishOr(build), (held) => configured.build(held, []));
                    }),
                    configure,
                );
            }),
            { discard: true },
        );
        const fs = yield* FileSystem.FileSystem;
        const directory = join(root, project.data.root);
        const files = (yield* fs.readDirectory(directory)).filter((name) => /\.(?:cpp|mm|h|hpp|metal)$/u.test(name)).toSorted();
        const sources = yield* Effect.forEach(files, (name) => fs.readFileString(join(directory, name)).pipe(Effect.map((text) => [name, hash('sha256', text)])));
        const workload = hash('sha256', Formatter.formatJson(sources));
        const outFolder = join(root, outputDir);
        yield* fs.makeDirectory(outFolder, { recursive: true });
        yield* Effect.forEach(
            executables,
            Effect.fnUntraced(function* (executable) {
                const suite = basename(executable).replace(/\.exe$/iu, '');
                const measured = smoke ? ['--benchmark_dry_run=true'] : ['--benchmark_dry_run=false', `--benchmark_repetitions=${repetitions}`, '--benchmark_enable_random_interleaving=true'];
                const gate = yield* BenchGate.open({ root, ecosystem: 'cpp', suite, diagnostic: smoke, words, artifact: join(outFolder, `${suite}.suite.json`), ...gating });
                const pass = (outFile: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string>) =>
                    fs.remove(outFile, { force: true }).pipe(
                        Effect.andThen(run([join(root, executable), ...words, ...measured, ...flags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: root, env: counting, extendEnv: true, stdout: 'inherit', stderr: 'inherit' })),
                        Effect.andThen(fs.readFileString(outFile)),
                        Effect.flatMap((text) => decodeGoogleBenchmark(text, suite, outFile, { workload, repetitions: smoke ? 1 : repetitions, diagnostic: smoke })),
                    );
                yield* gate.measure(
                    Effect.fnUntraced(function* (index) {
                        const outFile = (kind: string) => join(outFolder, `${suite}${index === 0 ? '' : `.${index}`}${kind}.json`);
                        const timed = yield* pass(outFile(''), smoke ? [] : [`--benchmark_min_warmup_time=${minWarmupTime}`], {});
                        const counted = Record.isEmptyReadonlyRecord(timed.counting) ? Option.none() : Option.some(yield* pass(outFile('.counts'), smoke ? [] : COUNTING_FLAGS, timed.counting));
                        return Option.match(counted, {
                            onNone: () => timed.suite,
                            onSome: ({ suite: counts }) =>
                                new Suite({
                                    ...timed.suite,
                                    benchmarks: timed.suite.benchmarks.map((entry) => {
                                        const beside = counts.benchmarks.find(({ name }) => name === entry.name);
                                        const error = [entry.error, beside === undefined ? 'the counting run skipped it' : beside.error].filter((held) => held !== undefined);
                                        return { ...entry, metrics: { ...beside?.metrics, ...entry.metrics }, ...(Array.isReadonlyArrayNonEmpty(error) && { error: Array.dedupe(error).join(', ') }) };
                                    }),
                                }),
                        });
                    }),
                );
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
