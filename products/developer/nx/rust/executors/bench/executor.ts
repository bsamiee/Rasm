import { join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Option, Result, Schema } from 'effect';
import { Paired } from '#/executors/bench/paired';
import { Reports } from '#/executors/bench/reports';

// --- [MODELS] --------------------------------------------------------------------------

const Harness = Schema.Literals(['timing', 'alloc', 'counters', 'instructions', 'paired']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
            package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
            targets: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\\/]+$/u)), profile: Harness })).annotate({ description: 'Benchmark targets with instrumented or timing harness profiles' }),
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
            const toolchain = yield* profile === 'smoke' ? Effect.undefined : Effect.map(run(['rustc', '--version'], { cwd: directory }), ({ stdout }) => stdout.trim());
            const suites = yield* Effect.forEach(
                selected,
                Effect.fnUntraced(function* ({ name }) {
                    const suite = `${project.name}-${name}`;
                    const folder = join(out, name);
                    const gate = yield* BenchGate.open({ root, ecosystem: 'rust', suite, toolchain, diagnostic: profile === 'smoke' || profile === 'paired', words, artifact: join(folder, 'suite.json'), ...gating });
                    return { name, suite, folder, gate };
                }),
            );
            yield* fs.remove(out, { recursive: true, force: true });
            yield* fs.makeDirectory(out, { recursive: true });
            yield* Effect.forEach(
                suites,
                Effect.fnUntraced(function* ({ name, suite, folder, gate }) {
                    const json = join(folder, 'metrics.json');
                    const measured = (benchmarks: Suite['benchmarks'], commit?: string) => NxWorkspace.decode(Suite, folder)({ ecosystem: 'rust', suite, benchmarks, host: { platform, arch, ...(commit !== undefined && { commit }) } });
                    yield* fs.makeDirectory(folder, { recursive: true });
                    const command = [...prefix, '--bench', name] as const;
                    const result = yield* Match.value(profile).pipe(
                        Match.when('smoke', () => run([...command, '--', '--test', ...words], { cwd: directory, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.as(Option.none<Suite>()))),
                        Match.when(
                            'paired',
                            Effect.fnUntraced(function* () {
                                const { baseline, sha } = yield* pairedBaseline === undefined
                                    ? Effect.flatMap(BenchGate.base({ root, ref: baseRef }), (base) => Effect.map(Paired.build(command, resolve(base.tree, cwd)), (binary) => ({ baseline: binary, sha: base.sha })))
                                    : Effect.succeed({ baseline: resolve(root, pairedBaseline), sha: undefined });
                                const sides = yield* Paired.run({ command, cwd: directory, folder, baseline });
                                const [base, head] = yield* Effect.all([measured(sides.baseline, sha), measured(sides.candidate)]);
                                yield* gate.compare(base, head);
                                return Option.none<Suite>();
                            }),
                        ),
                        Match.when('instructions', () =>
                            run([...prefix, '--bench', 'timing', '--', '--list'], { cwd: directory, stderr: 'inherit' }).pipe(
                                Effect.map(({ stdout }) => Array.filterMap(stdout.split(/\r?\n/u), (line) => Result.fromNullishOr(/^(?<id>.+): benchmark$/u.exec(line)?.groups?.['id'], () => undefined))),
                                Effect.tap(() => run([...command, '--', ...words], { cwd: directory, env: { GUNGRAUN_HOME: folder, GUNGRAUN_SAVE_SUMMARY: 'json' }, stdout: 'inherit', stderr: 'inherit' })),
                                Effect.flatMap((ids) => Reports.callgrind(folder, ids)),
                                Effect.flatMap(measured),
                                Effect.asSome,
                            ),
                        ),
                        Match.when(
                            Match.is('alloc', 'counters'),
                            Effect.fnUntraced(function* (mode: Parameters<typeof Reports.native>[0]) {
                                const executable = yield* Paired.build(command, directory);
                                const sample = () =>
                                    fs.remove(json, { force: true }).pipe(
                                        Effect.andThen(run([executable, ...words], { cwd: directory, env: { RASM_BENCH_OUTPUT: json }, stdout: 'inherit', stderr: 'inherit' })),
                                        Effect.andThen(Reports.native(mode, json)),
                                        Effect.flatMap((rows) => measured(rows)),
                                    );
                                const first = yield* sample();
                                const rounds = gating.baselinesDir === undefined ? 1 : gate.required(first, 'stored');
                                const rest = yield* Effect.forEach(Array.makeBy(rounds, () => undefined).slice(1), sample);
                                return Option.some(yield* Suite.merge(Array.make(first, ...rest)));
                            }),
                        ),
                        Match.orElse(() => run([...command, '--', ...words], { cwd: directory, env: { CRITERION_HOME: folder }, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.andThen(Reports.criterion(folder)), Effect.flatMap(measured), Effect.asSome)),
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
