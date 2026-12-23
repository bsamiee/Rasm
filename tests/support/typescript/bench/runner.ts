import { basename, join } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { BenchGate } from '@rasm/benchmark/gate';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, flow, Option, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { searchForWorkspaceRoot } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSuite = Schema.decodeEffect(Suite);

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
    readonly suites: Readonly<Record<Name, (context: { readonly workspace: string; readonly profiles: string; readonly mode: 'compare' | Modes[number] }) => Effect.Effect<(typeof Suite.Encoded)['benchmarks'], E, R>>>;
    readonly prepare?: (tree: string) => Effect.Effect<unknown, E2, R2>;
}) => {
    const names = Struct.keys(suites);
    return Command.make(
        basename(project),
        {
            suite: Flag.Literals('suite', ['all', ...names]).pipe(Flag.withDefault('all'), Flag.withDescription('Suite to measure')),
            mode: Flag.Literals('mode', ['compare', ...modes]).pipe(Flag.withDefault('compare'), Flag.withDescription('Measure for comparison, or run each suite once under a profile')),
            base: Flag.String('base').pipe(Flag.withSchema(Schema.NonEmptyString), Flag.optional, Flag.withDescription('Checkout every suite is compared with in alternating rounds, without which each runs once and gets no verdict')),
        },
        Effect.fnUntraced(function* ({ suite, mode, base }) {
            const root = searchForWorkspaceRoot(project);
            const artifacts = join(root, '.artifacts/bench', ecosystem);
            const profiles = join(artifacts, 'profiles');
            const sides = yield* base.pipe(
                Option.map((tree) => Effect.andThen(prepare?.(tree) ?? Effect.void, run(['git', 'rev-parse', 'HEAD'], { cwd: tree })).pipe(Effect.map(({ stdout }) => ({ base: { root: tree, sha: stdout.trim() }, head: { root } })))),
                Effect.transposeOption,
            );
            yield* Effect.validate(
                suite === 'all' ? names : [suite],
                Effect.fnUntraced(function* (selected) {
                    const measure = ({ root: workspace }: { readonly root: string }) => Effect.flatMap(suites[selected]({ workspace, profiles, mode }), (benchmarks) => decodeSuite({ ecosystem, suite: selected, host: { platform, arch, nodeVersion: versions.node, v8Version: versions.v8 }, benchmarks }));
                    const gate = yield* BenchGate.open({ ecosystem, suite: selected, artifact: join(artifacts, `${selected}.json`), ...Policy.defaults });
                    yield* Option.match(sides, { onNone: () => Effect.flatMap(measure({ root }), gate.publish), onSome: (held) => gate.paired({ ...held, measure }) });
                }),
                { discard: true },
            ).pipe(Effect.catch(flow(Array.map(Cause.makeFailReason), Cause.fromReasons, Effect.failCause)));
        }, Effect.scoped),
    ).pipe(Command.withDescription('Measure benchmark suites, against another checkout where one is given'), Command.run({ version: '0.1.0' }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBenchmarks };
