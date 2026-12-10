import { availableParallelism, cpus } from 'node:os';
import { join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, DateTime, Effect, FileSystem, Match, Option, Schema } from 'effect';
import { Paired } from '#/executors/bench/paired';
import { Reports } from '#/executors/bench/reports';

// --- [MODELS] --------------------------------------------------------------------------

const Profile = Schema.Literals(['timing', 'alloc', 'counters', 'paired', 'paired-baseline', 'smoke']);
const Targets = Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\\/]+$/u)), profile: Schema.Literals(['timing', 'alloc', 'counters', 'paired']) }));
// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
        package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
        targets: Targets.annotate({ description: 'Benchmark targets with instrumented or timing harness profiles' }),
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root for fresh raw benchmark reports' }),
        baselinesDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root for committed benchmark baselines' }),
        ledgerPath: Schema.NonEmptyString.annotate({ description: 'TSV ledger relative to the workspace root' }),
        profile: executor.defaulted(Profile, 'timing', 'Measurement profile'),
        pairedBaseline: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Existing baseline Tango binary built from the committed source, relative to the workspace root' }),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Update the git HEAD ratcheted baseline'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Override the baseline ratchet'),
        alpha: executor.defaulted(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })), 0.01, 'Significance level for comparisons'),
        minDeltaRatio: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Minimum timing regression ratio'),
        noiseFloorNs: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 1, 'Minimum timing regression in nanoseconds'),
        tailRatio: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.1, 'Maximum tolerated P90 latency regression ratio'),
    }).annotate({ description: 'Runs isolated Criterion, allocation, counter, and Tango benchmarks with statistical regression gating' }),
    function* ({ cwd, package: pkg, targets, outputDir, baselinesDir, ledgerPath, profile, pairedBaseline, updateBaseline, forceBaselineReset, alpha, minDeltaRatio, noiseFloorNs, tailRatio, __unparsed__: words }, { root, project }) {
        const directory = resolve(root, cwd);
        const fs = yield* FileSystem.FileSystem;
        const policy = Policy.make({ alpha, minDeltaRatio, noiseFloorNs, tailRatio, instructionMinDeltaRatio: 0.01 });
        const prefix = ['cargo', 'bench', '--locked', '--package', pkg] as const;
        const out = resolve(root, outputDir, profile);
        const runProfile = Match.value(profile).pipe(
            Match.when('smoke', () => 'timing' as const),
            Match.when('paired-baseline', () => 'paired' as const),
            Match.orElse((mode) => mode),
        );
        const selected = targets.filter((target) => target.profile === runProfile);
        const isPaired = profile === 'paired' || profile === 'paired-baseline';
        yield* Effect.when(NxError.of({ _tag: 'Refused', detail: 'Tango requires the fixed unfiltered comparison arguments' }, project.name), Effect.succeed(isPaired && words.length > 0));
        yield* Effect.filterOrFail(Effect.succeed(selected), Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `${profile} benchmark targets` }, project.name));
        yield* Effect.when(NxError.of({ _tag: 'Refused', detail: 'baseline updates require an unfiltered benchmark run' }, project.name), Effect.succeed(updateBaseline && (words.length > 0 || profile === 'smoke' || isPaired)));
        yield* fs.remove(out, { recursive: true, force: true });
        yield* fs.makeDirectory(out, { recursive: true });
        yield* Effect.forEach(
            selected,
            Effect.fnUntraced(function* ({ name, profile: harness }) {
                const suite = `${project.name}-${name}`;
                const folder = join(out, name);
                const json = join(folder, 'metrics.json');
                const [capturedAt, commit] = yield* Effect.all([
                    DateTime.now.pipe(Effect.map(DateTime.formatIso)),
                    run(['git', 'rev-parse', 'HEAD'], { cwd: root }).pipe(
                        Effect.map(({ stdout }) => stdout.trim()),
                        Effect.orElseSucceed(() => ''),
                    ),
                ]);
                const cpuModel = cpus()[0]?.model;
                const candidateHost = { platform, arch, capturedAt, cpuCores: availableParallelism(), ...(cpuModel === undefined ? {} : { cpuModel }), ...(commit.length > 0 && { commit }) };
                const candidateSuite = (benchmarks: Suite['benchmarks']) => Suite.make({ ecosystem: 'rust', suite, host: candidateHost, benchmarks });
                yield* fs.makeDirectory(folder, { recursive: true });
                const command = [...prefix, '--bench', name] as const;
                const pairedPath = Effect.gen(function* () {
                    const { stdout } = yield* run(['git', 'rev-parse', 'HEAD'], { cwd: root });
                    const cache = resolve(root, outputDir, 'paired-baselines', stdout.trim(), name);
                    yield* fs.makeDirectory(cache, { recursive: true });
                    return join(cache, platform === 'win32' ? 'paired.exe' : 'paired');
                });
                const result = yield* Match.value(profile).pipe(
                    Match.when('smoke', () => run([...command, '--', '--test', ...words], { cwd: directory, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.as(Option.none<Suite>()))),
                    Match.when('paired-baseline', () =>
                        pairedPath.pipe(
                            Effect.flatMap((destination) => Paired.capture(command, directory, destination)),
                            Effect.as(Option.none<Suite>()),
                        ),
                    ),
                    Match.when('paired', () =>
                        (pairedBaseline === undefined ? pairedPath : Effect.succeed(resolve(root, pairedBaseline))).pipe(
                            Effect.flatMap((baseline) => Paired.run({ command, cwd: directory, folder, baseline })),
                            Effect.flatMap(({ baseline, candidate, outcome }) => {
                                const old = candidateSuite(baseline);
                                const next = candidateSuite(candidate);
                                return BenchGate.compare({ root, ledgerPath, baseline: old, policy, candidate: next }).pipe(Effect.andThen(Effect.fromResult(outcome)), Effect.as(Option.none<Suite>()));
                            }),
                        ),
                    ),
                    Match.orElse(() =>
                        run([...command, '--', ...words], { cwd: directory, env: { CRITERION_HOME: folder, RASM_BENCH_OUTPUT: json }, stdout: 'inherit', stderr: 'inherit' }).pipe(
                            Effect.andThen(harness === 'alloc' || harness === 'counters' ? Reports.native(harness, json) : Reports.criterion(folder)),
                            Effect.map(candidateSuite),
                            Effect.asSome,
                        ),
                    ),
                );
                yield* Option.map(
                    result,
                    Effect.fnUntraced(function* (candidate) {
                        const baselineFile = Suite.resolvePath({ directory: resolve(root, baselinesDir), ecosystem: candidate.ecosystem, suite });
                        const prior = yield* Suite.read(baselineFile);
                        yield* Effect.filterOrFail(
                            Effect.succeed(candidate.benchmarks),
                            (entries) => new Set(entries.map(({ name: id }) => id)).size === entries.length,
                            () => NxError.of({ _tag: 'Refused', detail: 'benchmark identifiers must be unique' }, suite),
                        );
                        const migrated = candidate.benchmarks.filter(({ metrics }) => metrics['p_core_ratio']?.samples.some((ratio) => ratio < 0.95) === true);
                        yield* Option.liftPredicate(
                            migrated.map(({ name: id }) => id),
                            Array.isReadonlyArrayNonEmpty<string>,
                        ).pipe(
                            Option.map((findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'P-core residency below 95%; counter measurements are invalid', findings }, suite))),
                            Effect.transposeOption,
                        );
                        const retained = candidate.benchmarks.filter(({ metrics }) => [metrics['curr_bytes'], metrics['live_bytes']].some((series) => series?.samples.some((bytes) => bytes > 0) === true));
                        yield* Option.liftPredicate(
                            retained.map(({ name: id }) => id),
                            Array.isReadonlyArrayNonEmpty<string>,
                        ).pipe(
                            Option.filter(() => Option.isNone(prior)),
                            Option.map((findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'cannot record a baseline with retained allocations', findings }, suite))),
                            Effect.transposeOption,
                        );
                        yield* candidate.writeAtomic(join(folder, 'suite.json'));
                        yield* BenchGate.run({ root, policy, baselineFile, candidate, ledgerPath, updateBaseline, forceBaselineReset });
                    }),
                ).pipe(Effect.transposeOption);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
