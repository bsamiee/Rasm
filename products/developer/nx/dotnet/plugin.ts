import { hash } from 'node:crypto';
import { basename, dirname, extname, format, join, parse, posix, relative } from 'node:path';
import { env, platform } from 'node:process';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, type CreateNodesResult, DependencyType, hashArray, normalizePath, type ProjectConfiguration, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, emitPluginWorkerLog, hashFile, isCI } from '@nx/devkit/internal';
import { globbed, within } from '@rasm/nx/files';
import { aggregated, type Anchor, anchored, caching, EXECUTORS, inferring, linking, Named } from '@rasm/nx/inference';
import { line, run, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Duration, Effect, Equivalence, FileSystem, Function, Graph, Option, type PlatformError, Record, Result, Schema, Stream, String, Struct, Tuple } from 'effect';
import { CommandLine } from 'effect/process';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import which from 'which';
import plugin from '#/package.json' with { type: 'json' };
import { ANALYZER, Node, targets } from '#/targets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS = ['.csproj', '.fsproj', '.vbproj'];
const FILES = `**/*{${[...PROJECTS, '.slnx', '.sln'].join(',')}}`;
const SIDES = combineGlobPatterns(['*{.props,.targets}', 'global.json', 'Directory.Build.rsp', 'nuget.config', 'NuGet.config', 'NuGet.Config'].map((file) => `**/${file}`));
const PLATFORMS: Readonly<Record<string, NodeJS.Platform>> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const ENVIRONMENT = { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1', DOTNET_DbgEnableMiniDump: '1', DOTNET_DbgMiniDumpType: '1', DOTNET_EnableCrashReport: '1' } as const;
const SOURCE = format({ dir: dirname(dirname(ANALYZER)), name: parse(ANALYZER).name, ext: '.csproj' });
const SUMS = format({ dir: dirname(ANALYZER), name: parse(ANALYZER).name, ext: '.sha256' });

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(
    Schema.Struct({
        nodes: Schema.Array(Node),
        solutions: Schema.Record(Schema.String, Schema.Struct({ members: Schema.Array(Schema.String), inputs: Schema.Array(Schema.String), upgrade: Schema.Array(Schema.String) })),
        failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
        evaluated: Schema.Array(Schema.String),
        probed: Schema.Array(Schema.String),
        variables: Schema.Array(Schema.String),
    }),
);
const Timeout = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600));

// --- [OPERATIONS] ----------------------------------------------------------------------

const external = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;

const limited = (node: Node): Option.Option<readonly NodeJS.Platform[]> => {
    const mapped = Array.getSomes(node.platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase())));
    const supported = Array.dedupe(mapped);
    return Option.liftPredicate(supported, () => mapped.length > 0 && mapped.length === node.platforms.length && supported.length < Array.dedupe(Record.values(PLATFORMS)).length);
};

const hosted = (node: Node) => Option.match(limited(node), { onNone: Function.constTrue, onSome: (supported) => supported.includes(platform) });

const republish = (workspaceRoot: string) => `${line(['dotnet', 'publish', relative(workspaceRoot, SOURCE), '--output', relative(workspaceRoot, dirname(ANALYZER))])} builds it`;

const ready = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const [host, present, sourced, sums] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(ANALYZER), fs.exists(SOURCE), Effect.option(fs.readFileString(SUMS))], { concurrency: 'unbounded' });
    const resolved = Result.fromNullishOr(host, () => 'no folder of PATH holds dotnet').pipe(Result.filterOrFail(Function.constant(present), () => `${relative(workspaceRoot, ANALYZER)} is absent, ${republish(workspaceRoot)}`));
    yield* Result.getFailure(resolved).pipe(
        Option.filter(() => matched.some((file) => PROJECTS.includes(extname(file)))),
        Option.map((reason) => Effect.sync(() => emitPluginWorkerLog('warn', `No MSBuild project of the workspace enters the graph, as ${reason}`))),
        Effect.transposeOption,
    );
    const compiled = Effect.map(
        globbed(workspaceRoot, [posix.join(normalizePath(relative(workspaceRoot, dirname(SOURCE))), '**/*.cs')]),
        Array.map((at) => join(workspaceRoot, at)),
    );
    const changed = Effect.fromOption(sums).pipe(
        Effect.map((text) => Array.map(text.split('\n').filter(String.isNonEmpty), (row) => [join(dirname(SOURCE), row.slice(row.indexOf(' ')).trim()), row.slice(0, row.indexOf(' ')).toLowerCase()] as const)),
        Effect.flatMap((rows) =>
            Effect.zipWith(
                Effect.filter(rows, ([file, digest]) => Effect.match(fs.readFile(file), { onFailure: () => true, onSuccess: (bytes) => hash('sha256', bytes) !== digest }), { concurrency: 'unbounded' }),
                compiled,
                (differing, found) => [...differing.map(Tuple.get(0)), ...Array.difference(found, rows.map(Tuple.get(0)))],
            ),
        ),
        Effect.orElseSucceed(() => [SUMS]),
    );
    const newer = Result.isSuccess(resolved) && sourced ? yield* changed : [];
    return newer.length === 0 ? Result.getSuccess(resolved) : yield* new Cause.UnknownError(newer, `${relative(workspaceRoot, ANALYZER)} predates ${newer.map((file) => relative(workspaceRoot, file)).join(', ')}, ${republish(workspaceRoot)}`);
});

const analyze = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const argv = ['dotnet', ANALYZER, workspaceRoot] as const;
    const [fs, seconds, dumps] = yield* Effect.all([FileSystem.FileSystem, Timeout, Config.option(Config.String('DOTNET_DbgMiniDumpName'))]);
    yield* Effect.forEach(Option.toArray(dumps), (at) => fs.makeDirectory(dirname(at), { recursive: true }), { discard: true });
    const report = yield* spawned(argv, { cwd: workspaceRoot, env: ENVIRONMENT, stdin: Stream.encodeText(Stream.make(matched.join('\n'))), detached: undefined, forceKillAfter: '100 millis' }).pipe(
        Effect.timeoutOrElse({ duration: Duration.seconds(seconds), orElse: () => new Cause.UnknownError(seconds, `${CommandLine.display(argv)} ran past ${Duration.format(Duration.seconds(seconds))}, set NX_DOTNET_PROJECT_GRAPH_TIMEOUT to a higher count of seconds`) }),
        Effect.flatMap(Schema.decodeEffect(Report)),
        Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${CommandLine.display(argv)} printed a report this plugin cannot read, as ${relative(workspaceRoot, ANALYZER)} predates the plugin, ${republish(workspaceRoot)}`)),
    );
    const known = new Set(yield* globbed(workspaceRoot, Array.dedupe([...report.nodes.flatMap(({ inputs, loaded }) => [...inputs, ...loaded]), ...Record.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])])));
    const placed = Record.fromIterableWith(report.nodes, (node) => [dirname(node.file), node] as const);
    return {
        ...report,
        solutions: Record.map(report.solutions, ({ members, inputs, upgrade }) => ({ members, inputs: inputs.filter((input) => known.has(input)), upgrade: upgrade.filter((input) => known.has(input)) })),
        nodes: report.nodes.map((node) => ({
            ...node,
            inputs: node.inputs.filter((input) => known.has(input)),
            loaded: node.loaded.filter((input) => known.has(input)),
            references: node.references.filter((reference) => reference.linked || Option.match(Record.get(placed, reference.root), { onNone: Function.constTrue, onSome: hosted })),
        })),
    };
});

const relate = (nodes: readonly Node[], projects: Readonly<Record<string, ProjectConfiguration>>): readonly RawProjectGraphDependency[] =>
    nodes.flatMap(({ file, references, packages, implicit }) => {
        const source = dirname(file);
        const pinned = Record.fromIterableWith(packages, (reference) => [reference.id, reference] as const);
        return [
            ...references.map((reference): RawProjectGraphDependency => ({ source, target: reference.root, ...(reference.declared === file && reference.linked ? { type: DependencyType.static, sourceFile: file } : { type: DependencyType.implicit }) })),
            ...Array.getSomes(implicit.map((name) => Record.get(projects, name))).map(({ root }): RawProjectGraphDependency => ({ source, target: root, type: DependencyType.implicit })),
            ...packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source, target: external(reference), type: DependencyType.implicit })),
            ...packages.flatMap((reference) => Array.getSomes(reference.dependencies.map((dependency) => Record.get(pinned, dependency))).map((target): RawProjectGraphDependency => ({ source: external(reference), target: external(target), type: DependencyType.static }))),
        ];
    });

const releasable = (node: Node) => node.versioned && (node.packable || node.publishable);

const listing = (workspaceRoot: string, node: Node) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'dotnet-external', `${hashArray([node.file])}.txt`);

const define = (nodes: readonly Node[], anchor: Anchor) => {
    const placed = Record.fromEntries(nodes.map((node, index) => [dirname(node.file), { index, released: releasable(node) }] as const));
    const referenced = Graph.fromSnapshot({
        type: 'directed',
        nodes: nodes.map((data, index) => ({ index, data })),
        edges: nodes.flatMap((node, source) => Array.getSomes(node.references.map(({ root }) => Record.get(placed, root))).map(({ index: target, released }) => ({ source, target, data: released }))).map((edge, index) => ({ ...edge, index })),
    });
    const unreleased = Graph.mutate(referenced, (mutable) => {
        Graph.filterEdges(mutable, (released) => !released);
    });
    const reached = (graph: typeof referenced, node: Node): readonly Node[] => graph.pipe(Graph.dfs({ start: Option.toArray(Option.map(Record.get(placed, dirname(node.file)), Struct.get('index'))) }), Graph.values, Array.fromIterable);
    const carried = (node: Node) => reached(unreleased, node).flatMap(({ releases }) => Array.fromNullishOr(releases));
    return nodes.map((node): [string, CreateNodesResult] => {
        const closure = reached(referenced, node);
        const tags = [...(releasable(node) ? ['release'] : []), ...Option.match(limited(node), { onNone: () => [], onSome: (supported) => supported.map((held) => `os:${held}`) }), ...node.tags];
        const listed = Option.liftPredicate(relative(anchor.workspaceRoot, listing(anchor.workspaceRoot, node)), () => node.external.length > 0);
        const project = {
            root: dirname(node.file),
            name: node.name,
            metadata: { technologies: ['dotnet', node.language] },
            targets: targets({ ...node, inputs: Array.dedupe(closure.flatMap(({ inputs }) => inputs)), test: node.test && hosted(node) }, closure, listed, anchor),
            ...(releasable(node) && { release: { version: { versionActions: `${plugin.name}/release/version-actions`, versionActionsOptions: { manifest: basename(node.file), releases: Array.dedupeWith(carried(node), Equivalence.mapInput(Equivalence.String, Struct.get('unshipped'))) } } } }),
            ...(tags.length > 0 && { tags }),
        };
        const externalNodes = Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [external(reference), { type: 'nuget', name: external(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } }]);
        return [node.file, { projects: { [project.root]: project }, externalNodes }];
    });
};

const infer = Effect.fnUntraced(function* (matched: Array.NonEmptyReadonlyArray<string>, { workspaceRoot }: CreateNodesContext) {
    const fs = yield* FileSystem.FileSystem;
    const host = yield* ready(workspaceRoot, matched);
    const sdks = Effect.fromOption(host).pipe(
        Effect.flatMap(fs.realPath),
        Effect.flatMap((real) => Effect.map(fs.readDirectory(join(dirname(real), 'sdk')), (versions) => [real, ...versions.toSorted()])),
        Effect.orElseSucceed(Array.empty<string>),
    );
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly report: typeof Report.Type }, PlatformError.PlatformError>({
        name: 'dotnet.hash',
        modules: [import.meta.url, import.meta.resolve('#/targets')],
        depth: 2,
        keep: ({ report }) => report.failures.length === 0,
        extra: Effect.fnUntraced(function* ({ report: { nodes, probed, variables } }: { readonly report: typeof Report.Type }) {
            const [installed, present] = yield* Effect.all([sdks, Effect.forEach(probed, fs.exists, { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
            const files = Array.dedupe([ANALYZER, ...Array.cartesianWith([workspaceRoot], nodes.flatMap(Struct.get('restored')), join), ...nodes.flatMap(Struct.get('external'))]);
            const set = Record.fromEntries(Object.entries(env).map(([name, value]) => [name.toLowerCase(), value] as const));
            return [...installed, ...files.flatMap((file) => [relative(workspaceRoot, file), ...Array.fromNullishOr(hashFile(file))]), ...Array.zipWith(probed, present, (at, exists) => `${at} ${exists}`), ...variables.map((name) => `${name}=${set[name.toLowerCase()] ?? ''}`)];
        }),
    });
    const read = yield* host.pipe(
        Option.as(
            pass.recall(
                hashArray([...matched]),
                Effect.map(analyze(workspaceRoot, matched), (report) => ({
                    sources: Array.dedupe([...matched, SIDES, ...report.evaluated, ...report.nodes.flatMap(({ locks }) => locks), ...Record.values(report.solutions).flatMap(({ members, inputs, upgrade }) => [...members.filter(within), ...inputs, ...upgrade])]),
                    report,
                })),
            ),
        ),
        Effect.transposeOption,
        Effect.result,
    );
    const { nodes, solutions, failures } = read.pipe(Result.getSuccess, Option.flatten, Option.match({ onNone: (): Pick<typeof Report.Type, 'nodes' | 'solutions' | 'failures'> => ({ nodes: [], solutions: {}, failures: [] }), onSome: Struct.get('report') }));
    yield* link(workspaceRoot, ({ projects }) => relate(nodes, projects));
    yield* Effect.forEach(
        nodes.filter((node) => node.external.length > 0),
        (node) => {
            const at = listing(workspaceRoot, node);
            return Effect.flatMap(Effect.option(fs.readFileString(at)), (held) => (Option.contains(held, node.external.join('\n')) ? Effect.void : Effect.andThen(fs.makeDirectory(dirname(at), { recursive: true }), fs.writeFileString(at, node.external.join('\n')))));
        },
        { discard: true },
    );
    const anchor = anchored(workspaceRoot);
    const upgradable = yield* Effect.forEach(
        Record.toEntries(solutions),
        Effect.fnUntraced(function* ([file, { members, inputs, upgrade: feeds }]: readonly [string, (typeof solutions)[string]]) {
            const root = dirname(file);
            const named = yield* Effect.isSuccess(Effect.flatMap(fs.readFileString(join(workspaceRoot, root, 'package.json')), Schema.decodeEffect(Named)));
            const declared = Array.dedupe([file, ...inputs, ...members.filter(within)]).map((at) => posix.join('{workspaceRoot}', at));
            const moved = ['dotnet', relative(join(workspaceRoot, root), ANALYZER), 'upgrade', basename(file)] as const;
            const locked = ['dotnet', 'restore', basename(file), '--force-evaluate', '-p:RestoreLockedMode=false'] as const;
            const upgrade: TargetConfiguration = {
                executor: EXECUTORS.upgrade,
                options: { cwd: root, commands: [{ apply: moved, preview: [...moved, '--dry-run'], env: ENVIRONMENT }, { apply: locked }] },
                inputs: [...Array.dedupe([...declared, ...feeds.map((at) => posix.join('{workspaceRoot}', at))]), { externalDependencies: [] }],
                metadata: {
                    description: `Moves each central package version ${basename(file)} projects read to the newest release its version range admits and its consumers' frameworks support with ${line(moved)}, then rewrites lock files with ${line(locked)}`,
                    help: { command: 'dotnet restore --help', example: { options: { dryRun: true } } },
                },
            };
            const restored = line(['dotnet', 'restore', basename(file), '--locked-mode']);
            const restore: TargetConfiguration = {
                executor: 'nx:run-commands',
                options: { cwd: root, command: restored },
                cache: true,
                inputs: [...declared, { runtime: 'dotnet --version' }, { externalDependencies: [] }],
                metadata: {
                    description: `Fails where a lock file of ${basename(file)} disagrees with the central package versions, project files, or NuGet settings its projects read, with ${restored}, as task hashes reach a version change through lock files alone`,
                    help: { command: 'dotnet restore --help', example: { args: ['--verbosity', 'detailed'] } },
                },
            };
            const purged = ['dotnet', 'nuget', 'locals', 'all', '--clear'] as const;
            const clean: TargetConfiguration = {
                configurations: { cache: { commands: [purged], cwd: root } },
                metadata: { description: `Under configuration cache, empties every NuGet local folder ${basename(file)} reads, the global packages, HTTP cache, temp, and plugin cache, with ${line(purged)}`, help: { command: 'dotnet nuget locals --help', example: { args: [] } } },
            };
            return [
                file,
                {
                    projects: {
                        [root]: {
                            root,
                            ...(!named && { name: basename(file, extname(file)) }),
                            metadata: { technologies: ['dotnet'] },
                            targets: aggregated({ upgrade: { dotnet: upgrade }, check: { 'dotnet-restore': restore }, clean: { nuget: clean } }, 'dotnet', anchor),
                        },
                    },
                },
            ] satisfies [string, CreateNodesResult];
        }),
        { concurrency: 'unbounded' },
    );
    const results = [...define(nodes, anchor), ...upgradable];
    const refused = [...read.pipe(Result.getFailure, Option.toArray).map((error): [null, Error] => [null, error]), ...failures.map(({ file, message }): [string, Error] => [file, new Cause.UnknownError(file, message)])];
    return yield* refused.length === 0 ? Effect.succeed(results) : Effect.fail(new AggregateCreateNodesError(refused, results));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    FILES,
    inferring(Schema.Struct({}), run, function* (matched, _, context) {
        return yield* Array.match(matched, {
            onEmpty: () => Effect.as(link(context.workspaceRoot, Function.constant([])), []),
            onNonEmpty: (files) => infer(files, context),
        });
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
