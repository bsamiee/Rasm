import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
import type { ProjectConfiguration, ProjectGraph, ProjectGraphProjectNode, TargetConfiguration, TargetDependencyConfig } from '@nx/devkit';
import { Array, Cache, Cause, Duration, Effect, Exit, FileSystem, Match, Option, Path, Predicate, Record, Schema, Trie } from 'effect';
import type { createTaskId, getOutputs, normalizeDependencyConfigDefinition } from 'nx/src/tasks-runner/utils';
import type { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';

// --- [TYPES] ---------------------------------------------------------------------------

type Stated<T> = { readonly [K in keyof T]?: Schema.Top };

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Record(Schema.String, Schema.Unknown);
const Strings = Schema.String.pipe(Schema.Array, Schema.mutable);
const Dependency = Schema.Struct({ target: Schema.String, projects: Schema.optionalKey(Schema.Union([Schema.String, Strings])), dependencies: Schema.optionalKey(Schema.Boolean) } satisfies Stated<TargetDependencyConfig>);
const Help = Schema.Struct({ command: Schema.String, example: Schema.Struct({ options: Schema.optionalKey(Options), args: Schema.optionalKey(Strings) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const Target = Schema.Struct({
    executor: Schema.String,
    options: Schema.optionalKey(Options),
    configurations: Schema.optionalKey(Schema.Record(Schema.String, Options)),
    defaultConfiguration: Schema.optionalKey(Schema.String),
    outputs: Schema.optionalKey(Strings),
    dependsOn: Schema.Union([Schema.String, Dependency]).pipe(Schema.Array, Schema.mutable, Schema.optionalKey),
    cache: Schema.optionalKey(Schema.Boolean),
    continuous: Schema.optionalKey(Schema.Boolean),
    metadata: Schema.optionalKey(Schema.Struct({ help: Schema.optionalKey(Help) })),
} satisfies Stated<TargetConfiguration>);
const Node = Schema.Struct({
    type: Schema.Literals(['app', 'e2e', 'lib']),
    name: Schema.String,
    data: Schema.StructWithRest(Schema.Struct({ root: Schema.String, targets: Schema.optionalKey(Schema.Record(Schema.String, Target)), tags: Schema.optionalKey(Strings) } satisfies Stated<ProjectConfiguration>), [Options]),
} satisfies Stated<ProjectGraphProjectNode>);
const Edge = Schema.Struct({ source: Schema.String, target: Schema.String, type: Schema.String });
const Cached = Schema.fromJsonString(
    Schema.Struct({ nodes: Schema.Record(Schema.String, Node), dependencies: Schema.Record(Schema.String, Edge.pipe(Schema.Array, Schema.mutable)), errors: Schema.optionalKey(Schema.Array(Schema.Unknown).check(Schema.isMaxLength(0))) } satisfies Stated<ProjectGraph & { readonly errors: unknown }>),
).annotate({
    description: 'The project graph Nx caches in its workspace data directory, read as far as task rows need and served only where Nx recorded no error building it',
});
class Run extends Schema.Class<Run, { readonly brand: unique symbol }>('Run')(
    {
        command: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
        commands: Schema.Union([Schema.String, Schema.Struct({ command: Schema.String })]).pipe(Schema.Array, Schema.optionalKey),
        cwd: Schema.optionalKey(Schema.String),
    },
    { description: 'The options of an nx:run-commands task naming the shell lines it runs and the folder it runs them in' },
) {
    get lines() {
        return this.command === undefined || this.command === '' ? (this.commands ?? []).map((each) => (Predicate.isString(each) ? each : each.command)) : [Array.ensure(this.command).join(' ')];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const addressed = Effect.fnUntraced(function* (node: typeof Node.Type, target: string, stated: typeof Target.Type, configuration: Option.Option<string>, members: string[], outputs: string[]) {
    const options = { ...stated.options, ...stated.configurations?.[Option.getOrElse(configuration, () => stated.defaultConfiguration ?? '')] };
    const runs = yield* Match.value(stated.executor).pipe(
        Match.when('nx:noop', () => Effect.succeed({ _tag: 'Aggregate', members } as const)),
        Match.when('nx:run-commands', () => Effect.map(Schema.decodeEffect(Run)(options), (run) => ({ _tag: 'Commands', cwd: run.cwd ?? '.', lines: run.lines }) as const)),
        Match.orElse(() => Effect.succeed({ _tag: 'Executor' } as const)),
    );
    return { project: node.name, target, configuration, root: node.data.root, options, help: Option.fromUndefinedOr(stated.metadata?.help?.command), cached: stated.cache ?? false, continuous: stated.continuous ?? false, runs, outputs };
});

const graphs = Effect.runSync(
    Cache.makeWith(
        Effect.fnUntraced(function* ([root, file]: readonly [root: string, file: string, modified: number, size: bigint]) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const graph = yield* Effect.flatMap(fs.readFileString(file), Schema.decodeEffect(Cached));
            const runner = yield* Effect.tryPromise({
                try: (): Promise<{ readonly createTaskId: typeof createTaskId; readonly getOutputs: typeof getOutputs; readonly normalizeDependencyConfigDefinition: typeof normalizeDependencyConfigDefinition }> =>
                    import(pathToFileURL(createRequire(path.join(root, 'package.json')).resolve('nx/src/tasks-runner/utils')).href),
                catch: (cause) => new Cause.UnknownError(cause, `${root} resolves no nx`),
            });
            const { nodes } = graph;
            const targets = Record.values(nodes).flatMap((node) => Record.collect(node.data.targets ?? {}, (target, stated) => ({ node, target, stated })));
            const names = Array.dedupe(targets.map(({ target }) => target));
            const outputsFor = Option.liftThrowable(runner.getOutputs);
            const dependencyFor = Option.liftThrowable(runner.normalizeDependencyConfigDefinition);
            const addresses = targets.flatMap(({ node, target, stated }) => {
                const project = node.name;
                const dependencies: readonly TargetDependencyConfig[] = stated.executor === 'nx:noop' ? (stated.dependsOn ?? []).flatMap((entry) => Option.getOrElse(dependencyFor(entry, project, graph, names), Array.empty)) : [];
                const members = Array.dedupe(dependencies.filter((dependency) => dependency.target !== target && Object.hasOwn(node.data.targets ?? {}, dependency.target) && Array.ensure(dependency.projects ?? []).includes(project)).map(({ target: member }) => member));
                return [Option.none<string>(), ...Record.keys(stated.configurations ?? {}).map(Option.some)].map((configuration) => [node, target, stated, configuration, members] as const);
            });
            const rows = yield* Effect.forEach(addresses, ([node, target, stated, configuration, members]) => {
                const resolved = Option.getOrElse(configuration, () => stated.defaultConfiguration);
                const outputs = Option.getOrElse(outputsFor(nodes, { project: node.name, target, ...(resolved === undefined ? {} : { configuration: resolved }) }, {}), Array.empty<string>);
                return addressed(node, target, stated, configuration, members, outputs);
            });
            const roots = Trie.fromIterable(Record.values(nodes).map(({ name, data }) => [path.join(root, data.root, '/'), name] as const));
            return {
                tasks: new Map(rows.map((row) => [runner.createTaskId(row.project, row.target, Option.getOrUndefined(row.configuration)), row])),
                owner: (at: string) => Option.map(Trie.longestPrefixOf(roots, path.join(path.resolve(root, at), '/')), ([, project]) => project),
            };
        }),
        { capacity: 1, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero), requireServicesAt: 'lookup' },
    ),
);

const tasks = Effect.fnUntraced(function* (root: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const nx = yield* Effect.tryPromise({
        try: (): Promise<{ readonly workspaceDataDirectoryForWorkspace: typeof workspaceDataDirectoryForWorkspace }> => import(pathToFileURL(createRequire(path.join(root, 'package.json')).resolve('nx/src/utils/cache-directory')).href),
        catch: (cause) => new Cause.UnknownError(cause, `${root} resolves no nx`),
    });
    const folder = yield* Effect.try({ try: () => nx.workspaceDataDirectoryForWorkspace(root), catch: (cause) => new Cause.UnknownError(cause, `nx refuses the workspace data directory of ${root}`) });
    const file = path.join(folder, 'project-graph.json');
    const { mtime, size } = yield* fs.stat(file);
    return yield* Cache.get(graphs, [root, file, Option.match(mtime, { onNone: () => 0, onSome: (date) => date.getTime() }), size]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { tasks };
