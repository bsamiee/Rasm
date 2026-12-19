import { basename, join } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { createProjectGraphAsync } from '@nx/devkit';
import { readNxJsonFromDisk } from '@nx/devkit/internal';
import { BenchGate } from '@rasm/benchmark/gate';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Effect, flow, Option, Schema, Struct, UndefinedOr } from 'effect';
import { Command, Flag } from 'effect/cli';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { searchForWorkspaceRoot } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const restore = Effect.fnUntraced(function* (root: string) {
    const { projectName, targetName, configurationName } = yield* Config.all({ projectName: Config.NonEmptyString('NX_TASK_TARGET_PROJECT'), targetName: Config.NonEmptyString('NX_TASK_TARGET_TARGET'), configurationName: Config.option(Config.NonEmptyString('NX_TASK_TARGET_CONFIGURATION')) });
    const graph = yield* Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: NxError.from({ _tag: 'Refused', detail: 'could not construct the project graph' }, root) });
    const configuration = Option.getOrUndefined(configurationName);
    return NxWorkspace.restore({ root, projectName, targetName, taskGraph: createTaskGraph(graph, {}, [projectName], [targetName], configuration, {}), ...(configuration !== undefined && { configurationName: configuration }) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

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
            mode: Flag.Literals('mode', ['compare', ...modes]).pipe(Flag.withDefault('compare'), Flag.withDescription('Compare with the merge base, or run each suite once under a profile with no verdict')),
            base: Flag.String('base').pipe(Flag.withSchema(Schema.NonEmptyString), Flag.optional, Flag.withDescription('Ref whose merge base with HEAD the comparison measures, defaulting to the nx.json base')),
        },
        Effect.fnUntraced(function* ({ suite, mode, base }) {
            const root = searchForWorkspaceRoot(project);
            const artifacts = join(root, '.artifacts/bench', ecosystem);
            const staged = yield* mode === 'compare'
                ? Effect.asSome(
                      BenchGate.base({
                          root,
                          ref: Option.getOrElse(base, () => getBaseRef(readNxJsonFromDisk(root))),
                          prepare: (tree: string) =>
                              restore(root).pipe(
                                  Effect.flatMap((installed) => installed(tree)),
                                  Effect.andThen(UndefinedOr.match(prepare, { onUndefined: () => Effect.void, onDefined: (step) => step(tree) })),
                              ),
                      }),
                  )
                : Effect.succeedNone;
            yield* Effect.validate(
                suite === 'all' ? names : [suite],
                Effect.fnUntraced(function* (selected) {
                    const round = (workspace: string) => Effect.flatMap(suites[selected]({ workspace, profiles: join(artifacts, 'profiles'), mode }), (benchmarks) => Schema.decodeEffect(Suite)({ ecosystem, suite: selected, host: { platform, arch, nodeVersion: versions.node, v8Version: versions.v8 }, benchmarks }));
                    const gate = yield* BenchGate.open({ ecosystem, suite: selected, artifact: join(artifacts, `${selected}.json`), ...Policy.defaults });
                    yield* Option.match(staged, { onNone: () => Effect.flatMap(round(root), gate.publish), onSome: ({ sha, tree }) => gate.paired({ base: () => round(tree), head: () => round(root), baseCommit: sha }) });
                }),
                { discard: true },
            ).pipe(Effect.catch(flow(Array.map(Cause.makeFailReason), Cause.fromReasons, Effect.failCause)));
        }, Effect.scoped),
    ).pipe(Command.withDescription('Measure benchmark suites against the merge base of a Git ref, or profile them'), Command.run({ version: '0.1.0' }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBenchmarks };
