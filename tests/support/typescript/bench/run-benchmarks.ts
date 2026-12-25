import { basename, join, resolve } from 'node:path';
import { versions } from 'node:process';
import { Comparison } from '@rasm/benchmark/comparison';
import type { Suite } from '@rasm/benchmark/suite';
import { Thresholds } from '@rasm/benchmark/thresholds';
import { checkOutMergeBase } from '@rasm/nx/check-out-merge-base';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Config, Effect, flow, Option, Record, Schema, SchemaAST, Struct, UndefinedOr } from 'effect';
import { Command, Flag } from 'effect/cli';
import { searchForWorkspaceRoot } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const MinPairs = Schema.toType(Thresholds.fields.minPairs);

// --- [OPERATIONS] ----------------------------------------------------------------------

const runBenchmarks = <const Name extends string, const Modes extends readonly string[], E, R, E2 = never, R2 = never>({
    project,
    ecosystem,
    modes,
    suites,
    prepare,
}: {
    readonly project: string;
    readonly ecosystem: string;
    readonly modes: Modes;
    readonly suites: Readonly<Record<Name, (context: { readonly workspace: string; readonly environment: Readonly<Record<string, string>>; readonly profiles: string; readonly mode: 'compare' | Modes[number] }) => Effect.Effect<(typeof Suite.Measurement)['Encoded']['benchmarks'], E, R>>>;
    readonly prepare?: (tree: string) => Effect.Effect<unknown, E2, R2>;
}) => {
    const names = Struct.keys(suites);
    return Command.make(
        basename(project),
        {
            suite: Flag.Literals('suite', ['all', ...names]).pipe(Flag.withDefault('all'), Flag.withDescription('Suite to measure')),
            mode: Flag.Literals('mode', ['compare', ...modes]).pipe(Flag.withDefault('compare'), Flag.withDescription('Measure for comparison, or run each suite once under a profile')),
            minPairs: Flag.Int('min-pairs').pipe(Flag.withSchema(MinPairs), Flag.optional, Flag.withDescription(UndefinedOr.getOrThrow(SchemaAST.resolveDescription(MinPairs.ast)))),
            base: Flag.String('base').pipe(Flag.withSchema(Schema.NonEmptyString), Flag.optional, Flag.withDescription('Checkout every suite is compared with in alternating rounds, without which each runs once and gets no verdict')),
        },
        Effect.fnUntraced(function* ({ suite, mode, minPairs, base }) {
            const root = searchForWorkspaceRoot(project);
            const artifacts = resolve(root, yield* Config.NonEmptyString('ARTIFACTS_DIR').pipe(Config.withDefault('.artifacts')), 'bench', ecosystem);
            const profiles = join(artifacts, 'profiles');
            const baseCheckout = yield* base.pipe(
                Option.map((tree) => Effect.andThen(prepare?.(tree) ?? Effect.void, runProcess(['git', 'rev-parse', 'HEAD'], { cwd: tree })).pipe(Effect.map(({ text }) => ({ root: tree, commit: text })))),
                Effect.transposeOption,
            );
            yield* Effect.validate(
                suite === 'all' ? names : [suite],
                (selected) => {
                    const measured = (workspace: string) => () => Effect.map(suites[selected]({ workspace, environment: checkOutMergeBase.environmentIn({ root, tree: workspace }), profiles, mode }), (benchmarks) => ({ benchmarks }));
                    return Comparison.measure({
                        ecosystem,
                        suite: selected,
                        head: measured(root),
                        base: baseCheckout.pipe(
                            Option.map((tree) => ({ commit: tree.commit, measure: measured(tree.root) })),
                            Option.getOrUndefined,
                        ),
                        thresholds: Record.getSomes({ minPairs }),
                        host: { nodeVersion: versions.node, v8Version: versions.v8 },
                        report: join(artifacts, `${selected}.json`),
                    });
                },
                { discard: true },
            ).pipe(Effect.catch(flow(Array.map(Cause.makeFailReason), Cause.fromReasons, Effect.failCause)));
        }, Effect.scoped),
    ).pipe(Command.withDescription('Measure benchmark suites, against another checkout where one is given'), Command.run({ version: '0.1.0' }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBenchmarks };
