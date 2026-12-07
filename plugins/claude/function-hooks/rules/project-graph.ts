import type { ProjectConfiguration, ProjectGraph, ProjectGraphProjectNode, TargetConfiguration, TargetDependencyConfig } from '@nx/devkit';
import { Array, Cache, Duration, Effect, Exit, FileSystem, Glob, Option, Path, Predicate, Record, Schema, Trie, Tuple } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Stated<T> = { readonly [K in keyof T]?: Schema.Top };

// --- [MODELS] --------------------------------------------------------------------------

const Words = Schema.Union([Schema.String, Schema.Array(Schema.String)]);
const Options = Schema.Record(Schema.String, Schema.Unknown);
class Commands extends Schema.Opaque<Commands>()(Schema.Struct({ command: Schema.optionalKey(Words), commands: Schema.Union([Schema.String, Schema.Struct({ command: Schema.String })]).pipe(Schema.Array, Schema.optionalKey) })) {}
class Dependency extends Schema.Opaque<Dependency>()(Schema.Struct({ target: Schema.String, projects: Schema.optionalKey(Words), dependencies: Schema.optionalKey(Schema.Boolean) } satisfies Stated<TargetDependencyConfig>)) {}
const Target = Schema.Struct({
    executor: Schema.String,
    options: Schema.optionalKey(Options),
    configurations: Schema.optionalKey(Schema.Record(Schema.String, Options)),
    defaultConfiguration: Schema.optionalKey(Schema.String),
    dependsOn: Schema.Union([Schema.String, Dependency]).pipe(Schema.Array, Schema.optionalKey),
    cache: Schema.optionalKey(Schema.Boolean),
    continuous: Schema.optionalKey(Schema.Boolean),
    metadata: Schema.optionalKey(Schema.Struct({ help: Schema.optionalKey(Schema.Struct({ command: Schema.String })) })),
} satisfies Stated<TargetConfiguration>);
const Node = Schema.Struct({ data: Schema.Struct({ root: Schema.String, targets: Schema.optionalKey(Schema.Record(Schema.String, Target)) } satisfies Stated<ProjectConfiguration>) } satisfies Stated<ProjectGraphProjectNode>);
const Cached = Schema.fromJsonString(Schema.Struct({ nodes: Schema.Record(Schema.String, Node), errors: Schema.optionalKey(Schema.Array(Schema.Unknown).check(Schema.isMaxLength(0))) } satisfies Stated<ProjectGraph & { readonly errors: unknown }>));

// --- [OPERATIONS] ----------------------------------------------------------------------

const graphs = Effect.runSync(
    Cache.makeWith(
        Effect.fnUntraced(function* ([root, file]: readonly [root: string, file: string, mtime: Option.Option<Date>, size: bigint]) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const { nodes } = yield* Effect.flatMap(fs.readFileString(file), Schema.decodeEffect(Cached));
            const projects = Record.toEntries(nodes).map(([project, { data }]) => ({ project, folder: path.join(root, data.root), targets: data.targets ?? {} }));
            const stated = projects.flatMap((owner) => Record.collect(owner.targets, (target, declared) => ({ ...owner, ...declared, target })));
            const rows = stated.map(({ project, folder, targets, target, executor, configurations = {}, defaultConfiguration, dependsOn = [], cache = false, continuous = false, metadata, ...declared }) => {
                const options = { ...declared.options, ...(defaultConfiguration === undefined ? {} : configurations[defaultConfiguration]) };
                const { command = [], commands = [] } = Schema.decodeOption(Commands)(options).pipe(
                    Option.filter(() => executor === 'nx:run-commands'),
                    Option.getOrElse((): Commands => ({})),
                );
                const line = Array.ensure(command).join(' ');
                const dependencies = dependsOn.map((entry): Dependency => (Predicate.isString(entry) ? { target: entry } : entry)).filter((entry) => entry.dependencies !== true && Array.ensure(entry.projects ?? project).includes(project));
                const globs = executor === 'nx:noop' ? dependencies.map((entry) => Glob.make(entry.target)) : [];
                return {
                    project,
                    folder,
                    target,
                    options,
                    cwd: path.resolve(root, Predicate.isString(options['cwd']) ? options['cwd'] : '.'),
                    lines: line === '' ? commands.map((each) => (Predicate.isString(each) ? each : each.command)) : [line],
                    cached: cache,
                    continuous,
                    help: Option.fromUndefinedOr(metadata?.help?.command),
                    members: Record.keys(targets).filter((name) => name !== target && globs.some(Glob.match(name))),
                };
            });
            const folders = Trie.fromIterable(projects.map(({ project, folder }) => [path.join(folder, '/'), project] as const));
            return {
                root,
                tasks: new Map(rows.map((row) => [`${row.project}:${row.target}`, row])),
                owner: (at: string) => folders.pipe(Trie.longestPrefixOf(path.join(at, '/')), Option.map(Tuple.get(1))),
            };
        }),
        { capacity: 1, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero), requireServicesAt: 'lookup' },
    ),
);

const readProjectGraph = Effect.fnUntraced(function* (root: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const { mtime, size } = yield* fs.stat(file);
    return yield* Cache.get(graphs, [root, file, mtime, size]);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readProjectGraph };
