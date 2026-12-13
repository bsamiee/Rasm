import { join, resolve } from 'node:path';
import { platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Option, Schema, Struct } from 'effect';
import { Paired } from '#/executors/bench/paired';
import { Reports } from '#/executors/bench/reports';

// --- [MODELS] --------------------------------------------------------------------------

const Harness = Schema.Literals(['timing', 'alloc', 'heap', 'counters', 'paired']);
const Profile = Schema.Literals([...Harness.literals, 'paired-baseline', 'smoke']);
const Targets = Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\\/]+$/u)), profile: Harness }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
        package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
        targets: Targets.annotate({ description: 'Benchmark targets with instrumented or timing harness profiles' }),
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root for fresh raw benchmark reports' }),
        profile: executor.defaulted(Profile, 'timing', 'Measurement profile'),
        pairedBaseline: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Existing baseline Tango binary built from the committed source, relative to the workspace root' }),
        ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, tailRatio: 0.1 }),
    }).annotate({ description: 'Runs isolated Criterion, allocation, heap, counter, and Tango benchmarks with statistical regression gating' }),
    function* ({ cwd, package: pkg, targets, outputDir, profile, pairedBaseline, __unparsed__: words, ...gating }, { root, project }) {
        const directory = resolve(root, cwd);
        const fs = yield* FileSystem.FileSystem;
        const prefix = ['cargo', 'bench', '--locked', '--package', pkg] as const;
        const out = resolve(root, outputDir, profile);
        const runProfile = Match.value(profile).pipe(
            Match.when('smoke', () => 'timing' as const),
            Match.when('paired-baseline', () => 'paired' as const),
            Match.orElse((mode) => mode),
        );
        const selected = targets.filter((target) => target.profile === runProfile);
        const isPaired = profile === 'paired' || profile === 'paired-baseline';
        yield* isPaired && Array.isReadonlyArrayNonEmpty(words) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Tango requires the fixed unfiltered comparison arguments' }, project.name)) : Effect.void;
        yield* Array.isReadonlyArrayNonEmpty(selected) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Missing', expected: `${profile} benchmark targets` }, project.name));
        const suites = yield* Effect.forEach(
            selected,
            Effect.fnUntraced(function* ({ name, profile: harness }) {
                const suite = `${project.name}-${name}`;
                const folder = join(out, name);
                const gate = yield* BenchGate.open({ root, ecosystem: 'rust', suite, diagnostic: profile === 'smoke' || isPaired, words, artifact: join(folder, 'suite.json'), ...gating });
                return { name, harness, suite, folder, gate };
            }),
        );
        yield* fs.remove(out, { recursive: true, force: true });
        yield* fs.makeDirectory(out, { recursive: true });
        yield* Effect.forEach(
            suites,
            Effect.fnUntraced(function* ({ name, harness, suite, folder, gate }) {
                const json = join(folder, 'metrics.json');
                const measured = (benchmarks: Suite['benchmarks']) => Schema.decodeEffect(Suite)({ ecosystem: 'rust', suite, benchmarks }).pipe(Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [folder] }, suite)));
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
                            Effect.flatMap(
                                Effect.fnUntraced(function* ({ baseline, candidate, outcome }) {
                                    yield* gate.compare(yield* measured(baseline), yield* measured(candidate));
                                    yield* Effect.fromResult(outcome);
                                    return Option.none<Suite>();
                                }),
                            ),
                        ),
                    ),
                    Match.orElse(() =>
                        run([...command, '--', ...words], { cwd: directory, env: { CRITERION_HOME: folder, RASM_BENCH_OUTPUT: json }, stdout: 'inherit', stderr: 'inherit' }).pipe(
                            Effect.andThen(harness === 'timing' || harness === 'paired' ? Reports.criterion(folder) : Reports.native(harness, json)),
                            Effect.flatMap(measured),
                            Effect.asSome,
                        ),
                    ),
                );
                yield* Option.map(
                    result,
                    Effect.fnUntraced(function* (candidate) {
                        const migrated = candidate.benchmarks.filter(({ metrics }) => metrics['p_core_ratio']?.samples.some((ratio) => ratio < 0.95) === true);
                        yield* Option.liftPredicate(migrated.map(Struct.get('name')), Array.isReadonlyArrayNonEmpty<string>).pipe(
                            Option.map((findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'P-core residency below 95%; counter measurements are invalid', findings }, suite))),
                            Effect.transposeOption,
                        );
                        const retained = candidate.benchmarks.filter(({ metrics }) => [metrics['curr_bytes'], metrics['live_bytes']].some((series) => series?.samples.some((bytes) => bytes > 0) === true));
                        yield* Option.liftPredicate(retained.map(Struct.get('name')), Array.isReadonlyArrayNonEmpty<string>).pipe(
                            Option.filter(() => Option.isNone(gate.stored)),
                            Option.map((findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'cannot record a baseline with retained allocations', findings }, suite))),
                            Effect.transposeOption,
                        );
                        yield* gate.check(candidate);
                    }),
                ).pipe(Effect.transposeOption);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
