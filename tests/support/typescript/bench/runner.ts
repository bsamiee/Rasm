import { basename, join, posix, relative, sep } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Cause, Effect, flow, Option, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { searchForWorkspaceRoot } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBenchmarks = <const Name extends string, const Mode extends string, E, R>({
    project,
    ecosystem,
    modes,
    suites,
    install,
}: {
    readonly project: string;
    readonly ecosystem: string;
    readonly modes: Readonly<Record<Mode | 'default', 'gated' | 'update' | 'diagnostic'>>;
    readonly suites: Readonly<Record<Name, (context: { readonly workspace: string; readonly profiles: string; readonly mode: Mode | 'default'; readonly diagnostic: boolean; readonly paired: boolean }) => Effect.Effect<(typeof Suite.Encoded)['benchmarks'], E, R>>>;
    readonly install?: readonly [string, ...string[]];
}) => {
    const names = Struct.keys(suites);
    return Command.make(
        basename(project),
        {
            suite: Flag.Literals('suite', ['all', ...names]).pipe(Flag.withDefault('all'), Flag.withDescription('Suite to measure')),
            mode: Flag.Literals('mode', Struct.keys(modes)).pipe(Flag.withDefault('default'), Flag.withDescription('Compare with the baseline, record one, or measure without a verdict')),
            baseRef: Flag.String('base-ref').pipe(Flag.withSchema(Schema.NonEmptyString), Flag.optional, Flag.withDescription('Git ref whose merge base with HEAD is paired in alternating ABBA rounds')),
            updateBaseline: Flag.Boolean('updateBaseline').pipe(Flag.withDefault(false), Flag.withDescription('Record a baseline in place of comparing with one')),
            forceBaselineReset: Flag.Boolean('forceBaselineReset').pipe(Flag.withDefault(false), Flag.withDescription('Record a baseline looser than the committed one')),
            rounds: Flag.Int('rounds').pipe(Flag.withSchema(Schema.Int.check(Schema.isGreaterThan(0))), Flag.optional, Flag.withDescription('Minimum measurement rounds in stored baseline mode')),
            pairs: Flag.Int('pairs').pipe(Flag.withSchema(Schema.Int.check(Schema.isGreaterThanOrEqualTo(6))), Flag.optional, Flag.withDescription('Minimum ABBA round pairs in --base-ref mode')),
        },
        Effect.fnUntraced(function* ({ suite, mode, baseRef, updateBaseline, forceBaselineReset, rounds, pairs }) {
            const root = searchForWorkspaceRoot(project);
            const role = modes[mode];
            const paired = Option.isSome(baseRef);
            const artifacts = join(root, '.artifacts/bench', ecosystem);
            yield* paired && role !== 'gated' ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'a paired --base-ref run takes a gated mode' }, mode)) : Effect.void;
            const staged = yield* baseRef.pipe(
                Option.map(
                    Effect.fnUntraced(function* (ref: string) {
                        return yield* BenchGate.base({ root, ref, install: install ?? (yield* BenchGate.pnpmInstall(root)) });
                    }),
                ),
                Effect.transposeOption,
            );
            yield* Effect.validate(
                suite === 'all' ? names : [suite],
                Effect.fnUntraced(function* (selected) {
                    const round = (workspace: string) =>
                        Effect.flatMap(suites[selected]({ workspace, profiles: join(artifacts, 'profiles'), mode, diagnostic: role === 'diagnostic', paired }), (benchmarks) =>
                            Schema.decodeEffect(Suite)({ ecosystem, suite: selected, host: { platform, arch, nodeVersion: versions.node, v8Version: versions.v8 }, benchmarks }),
                        );
                    const gate = yield* BenchGate.open({
                        root,
                        project: relative(root, project).replaceAll(sep, posix.sep),
                        ecosystem,
                        suite: selected,
                        artifact: join(artifacts, `${selected}.json`),
                        diagnostic: paired || role === 'diagnostic',
                        updateBaseline: updateBaseline || role === 'update',
                        forceBaselineReset,
                        ...Policy.defaults,
                    });
                    yield* Option.match(staged, { onNone: () => gate.measure(() => round(root), Option.getOrUndefined(rounds)), onSome: ({ sha, tree }) => gate.paired({ base: () => round(tree), head: () => round(root), baseCommit: sha, minimum: Option.getOrUndefined(pairs) }) });
                }),
                { discard: true },
            ).pipe(Effect.catch(flow(Array.map(Cause.makeFailReason), Cause.fromReasons, Effect.failCause)));
        }, Effect.scoped),
    ).pipe(Command.withDescription('Measure benchmark suites against their committed baselines or a Git ref'), Command.run({ version: '0.1.0' }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBenchmarks };
