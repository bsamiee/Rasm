import { join, resolve } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Option, Schema } from 'effect';
import { Paired } from '#/executors/bench/paired';
import { Reports } from '#/executors/bench/reports';

// --- [MODELS] --------------------------------------------------------------------------

const Harness = Schema.Literals(['timing', 'alloc', 'counters', 'instructions', 'paired']);

const Targets = Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\\/]+$/u)), profile: Harness }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
            package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
            targets: Targets.annotate({ description: 'Benchmark targets with instrumented or timing harness profiles' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root for fresh raw benchmark reports' }),
            profile: executor.defaulted(Schema.Literals([...Harness.literals, 'smoke']), 'timing', 'Harness profile measured, smoke running the timing targets once ungated'),
            pairedBaseline: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Tango binary relative to the workspace root measured as the paired base in place of the merge-base build' }),
            baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run builds as its base'),
            ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, tailRatio: 0.1 }),
        }).annotate({ description: 'Runs isolated Criterion, allocation, counter, Callgrind, and merge-base paired Tango benchmarks with statistical regression gating' }),
        function* ({ cwd, package: pkg, targets, outputDir, profile, pairedBaseline, baseRef, __unparsed__: words, ...gating }, { root, project }) {
            const directory = resolve(root, cwd);
            const fs = yield* FileSystem.FileSystem;
            const prefix = ['cargo', 'bench', '--locked', '--package', pkg] as const;
            const out = resolve(root, outputDir, profile);
            const selected = targets.filter((target) => target.profile === (profile === 'smoke' ? 'timing' : profile));
            yield* profile === 'paired' && Array.isReadonlyArrayNonEmpty(words) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Tango requires the fixed unfiltered comparison arguments' }, project.name)) : Effect.void;
            yield* Array.isReadonlyArrayNonEmpty(selected) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Missing', expected: `${profile} benchmark targets` }, project.name));
            const suites = yield* Effect.forEach(
                selected,
                Effect.fnUntraced(function* ({ name, profile: harness }) {
                    const suite = `${project.name}-${name}`;
                    const folder = join(out, name);
                    const gate = yield* BenchGate.open({ root, ecosystem: 'rust', suite, diagnostic: profile === 'smoke' || profile === 'paired', words, artifact: join(folder, 'suite.json'), ...gating });
                    return { name, harness, suite, folder, gate };
                }),
            );
            yield* fs.remove(out, { recursive: true, force: true });
            yield* fs.makeDirectory(out, { recursive: true });
            yield* Effect.forEach(
                suites,
                Effect.fnUntraced(function* ({ name, harness, suite, folder, gate }) {
                    const json = join(folder, 'metrics.json');
                    const measured = (benchmarks: Suite['benchmarks']) => NxWorkspace.decode(Suite, folder)({ ecosystem: 'rust', suite, benchmarks });
                    yield* fs.makeDirectory(folder, { recursive: true });
                    const command = [...prefix, '--bench', name] as const;
                    const result = yield* Match.value(profile).pipe(
                        Match.when('smoke', () => run([...command, '--', '--test', ...words], { cwd: directory, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.as(Option.none<Suite>()))),
                        Match.when('paired', () =>
                            (pairedBaseline === undefined ? Effect.flatMap(BenchGate.base({ root, ref: baseRef }), ({ tree }) => Paired.build(command, resolve(tree, cwd))) : Effect.succeed(resolve(root, pairedBaseline))).pipe(
                                Effect.flatMap((baseline) => Paired.run({ command, cwd: directory, folder, baseline })),
                                Effect.flatMap(({ baseline, candidate }) => Effect.all([measured(baseline), measured(candidate)])),
                                Effect.flatMap(([baseline, candidate]) => gate.compare(baseline, candidate)),
                                Effect.as(Option.none<Suite>()),
                            ),
                        ),
                        Match.when('instructions', () =>
                            run([...prefix, '--bench', 'timing', '--', '--list'], { cwd: directory, stderr: 'inherit' }).pipe(
                                Effect.map(({ stdout }) => Array.filterMap(stdout.split(/\r?\n/u), (line) => Option.fromNullishOr(/^(?<id>.+): benchmark$/u.exec(line)?.groups?.['id']))),
                                Effect.tap(() => run([...command, '--', ...words], { cwd: directory, env: { GUNGRAUN_HOME: folder, GUNGRAUN_SAVE_SUMMARY: 'json' }, stdout: 'inherit', stderr: 'inherit' })),
                                Effect.flatMap((ids) => Reports.callgrind(folder, ids)),
                                Effect.flatMap(measured),
                                Effect.asSome,
                            ),
                        ),
                        Match.orElse(() =>
                            run([...command, '--', ...words], { cwd: directory, env: { CRITERION_HOME: folder, RASM_BENCH_OUTPUT: json }, stdout: 'inherit', stderr: 'inherit' }).pipe(
                                Effect.andThen(harness === 'alloc' || harness === 'counters' ? Reports.native(harness, json) : Reports.criterion(folder)),
                                Effect.flatMap(measured),
                                Effect.asSome,
                            ),
                        ),
                    );
                    yield* Option.match(result, { onNone: () => Effect.void, onSome: gate.check });
                }),
                { discard: true },
            );
        },
    ),
    { Harness },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
