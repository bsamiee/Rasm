import { hash } from 'node:crypto';
import { basename, dirname, extname, format, join, parse, posix, relative } from 'node:path';
import { env, platform } from 'node:process';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, type CreateNodesResult, DependencyType, hashArray, normalizePath, type ProjectConfiguration, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { combineGlobPatterns, emitPluginWorkerLog, globWithWorkspaceContext, hashFile, isCI } from '@nx/devkit/internal';
import { type Anchor, aggregated, anchored, caching, EXECUTORS, inferring, line, linking, manifested, Named, type Stated, within } from '@rasm/nx/inference';
import { run, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Duration, Effect, Equivalence, FileSystem, Function, Graph, Option, type PlatformError, Record, Result, Schema, Stream, String, Struct, Tuple } from 'effect';
import { CommandLine } from 'effect/process';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import which from 'which';
import plugin from '#/package.json' with { type: 'json' };
import { ANALYZER, dumping, ENVIRONMENT, Node, publishing, targets } from '#/targets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS = ['.csproj', '.fsproj', '.vbproj'];
const SOLUTIONS = ['.slnx', '.sln'];
const FILES = `**/*{${[...PROJECTS, ...SOLUTIONS].join(',')}}`;
const SIDES = combineGlobPatterns(['*{.props,.targets,.globalconfig}', 'global.json', 'Directory.Build.rsp', 'nuget.config', 'NuGet.config', 'NuGet.Config', '.editorconfig'].map((file) => `**/${file}`));
const PLATFORMS: Readonly<Record<string, NodeJS.Platform>> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const SOURCE = format({ dir: dirname(dirname(ANALYZER)), name: parse(ANALYZER).name, ext: '.csproj' });
const SUMS = format({ dir: dirname(ANALYZER), name: parse(ANALYZER).name, ext: '.sha256' });

// --- [MODELS] --------------------------------------------------------------------------

class Report extends Schema.Opaque<Report>()(
    Schema.Struct({
        nodes: Schema.Array(Node),
        solutions: Schema.Record(Schema.String, Schema.Struct({ members: Schema.Array(Schema.String), inputs: Schema.Array(Schema.String), upgrade: Schema.Array(Schema.String) })),
        failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
        evaluated: Schema.Array(Schema.String),
        probed: Schema.Array(Schema.String),
        variables: Schema.Array(Schema.String),
    }),
) {
    static readonly empty: Report = { nodes: [], solutions: {}, failures: [], evaluated: [], probed: [], variables: [] };
}
const Reported = Schema.fromJsonString(Report);
const Timeout = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600));

// --- [OPERATIONS] ----------------------------------------------------------------------

const external = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;

const limited = (node: Node): Option.Option<readonly NodeJS.Platform[]> => {
    const mapped = Array.getSomes(node.platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase())));
    const supported = Array.dedupe(mapped);
    return Option.liftPredicate(supported, () => mapped.length > 0 && mapped.length === node.platforms.length && supported.length < Array.dedupe(Record.values(PLATFORMS)).length);
};

const hosted = (node: Node) => Option.match(limited(node), { onNone: Function.constTrue, onSome: (supported) => supported.includes(platform) });

const published = (workspaceRoot: string) => `${line(['dotnet', 'publish', relative(workspaceRoot, SOURCE), '--output', relative(workspaceRoot, dirname(ANALYZER))])} builds it`;

const ready = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const [host, present, sourced, sums] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(ANALYZER), fs.exists(SOURCE), Effect.option(fs.readFileString(SUMS))], { concurrency: 'unbounded' });
    const resolved = Result.fromNullishOr(host, () => 'no folder of PATH holds dotnet').pipe(Result.filterOrFail(Function.constant(present), () => `${relative(workspaceRoot, ANALYZER)} is absent, ${published(workspaceRoot)}`));
    yield* Result.getFailure(resolved).pipe(
        Option.filter(() => matched.some((file) => PROJECTS.includes(extname(file)))),
        Option.map((reason) => Effect.sync(() => emitPluginWorkerLog('warn', `No MSBuild project of the workspace enters the graph, as ${reason}`))),
        Effect.transposeOption,
    );
    const compiled = Effect.map(
        Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [posix.join(normalizePath(relative(workspaceRoot, dirname(SOURCE))), '**/*.cs')])),
        Array.map((at) => join(workspaceRoot, at)),
    );
    yield* Effect.fromOption(sums).pipe(
        Effect.map((text) => Array.map(text.split('\n').filter(String.isNonEmpty), (row) => [join(dirname(SOURCE), row.slice(row.indexOf(' ')).trim()), row.slice(0, row.indexOf(' ')).toLowerCase()] as const)),
        Effect.flatMap((rows) =>
            Effect.zipWith(
                Effect.filter(rows, ([file, digest]) => Effect.match(fs.readFile(file), { onFailure: () => true, onSuccess: (bytes) => hash('sha256', bytes) !== digest }), { concurrency: 'unbounded' }),
                compiled,
                (changed, found) => [...changed.map(Tuple.get(0)), ...Array.difference(found, rows.map(Tuple.get(0)))],
            ),
        ),
        Effect.orElseSucceed(() => [SUMS]),
        Effect.filterOrFail(Array.isArrayEmpty, (files) => new Cause.UnknownError(files, `${relative(workspaceRoot, ANALYZER)} predates ${files.map((file) => relative(workspaceRoot, file)).join(', ')}, ${published(workspaceRoot)}`)),
        Effect.when(Effect.succeed(Result.isSuccess(resolved) && sourced)),
    );
    return Result.getSuccess(resolved);
});

const analyzed = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const argv = ['dotnet', ANALYZER, workspaceRoot] as const;
    const seconds = yield* Timeout;
    yield* dumping;
    const report = yield* spawned(argv, { cwd: workspaceRoot, env: ENVIRONMENT, stdin: Stream.encodeText(Stream.make(matched.join('\n'))), within: Duration.seconds(seconds) }).pipe(
        Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${error.message}, set NX_DOTNET_PROJECT_GRAPH_TIMEOUT to a higher count of seconds`)),
        Effect.flatMap(Schema.decodeEffect(Reported)),
        Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${CommandLine.display(argv)} printed a report this plugin cannot read, as ${relative(workspaceRoot, ANALYZER)} predates the plugin, ${published(workspaceRoot)}`)),
    );
    const known = new Set(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, Array.dedupe([...report.nodes.flatMap(({ inputs, loaded }) => [...inputs, ...loaded]), ...Record.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])]))));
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

const related = ({ nodes }: Report, projects: Readonly<Record<string, ProjectConfiguration>>): readonly RawProjectGraphDependency[] =>
    nodes.flatMap(({ file, references, packages, implicit }) => {
        const pinned = Record.fromIterableWith(packages, (reference) => [reference.id, reference] as const);
        return [
            ...references.map((reference): RawProjectGraphDependency => ({ source: dirname(file), target: reference.root, ...(reference.declared === file && reference.linked ? { type: DependencyType.static, sourceFile: file } : { type: DependencyType.implicit }) })),
            ...Array.getSomes(implicit.map((name) => Record.get(projects, name))).map(({ root }): RawProjectGraphDependency => ({ source: dirname(file), target: root, type: DependencyType.implicit })),
            ...packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source: dirname(file), target: external(reference), type: DependencyType.implicit })),
            ...packages.flatMap((reference) => Array.getSomes(reference.dependencies.map((dependency) => Record.get(pinned, dependency))).map((target): RawProjectGraphDependency => ({ source: external(reference), target: external(target), type: DependencyType.static }))),
        ];
    });

const releasable = (node: Node) => node.versioned && (node.packable || node.publishable);

const listing = (workspaceRoot: string, node: Node) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'dotnet-external', `${hashArray([node.file])}.txt`);

const solution = (closure: readonly Node[]) => (configuration: string) => {
    const assigned = closure.map((each) => [each.file, [each.evaluated, ...each.declared].find((mode) => mode.configuration.toLowerCase() === configuration.toLowerCase())?.configuration ?? each.evaluated.configuration, each.platform] as const);
    return assigned.every(([, held]) => held === configuration) ? {} : Record.fromIterableWith(assigned, ([file, held, pair]) => [file, `${held}|${pair}`] as const);
};

const projected = (nodes: readonly Node[], manifests: readonly Stated[], anchor: Anchor) => {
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
    return Array.zip(nodes, manifests).map(([node, manifest]): [string, CreateNodesResult] => {
        const closure = reached(referenced, node);
        const tags = [...(releasable(node) ? ['release'] : []), ...Option.match(limited(node), { onNone: () => [], onSome: (supported) => supported.map((held) => `os:${held}`) }), ...node.tags];
        const listed = Option.liftPredicate(relative(anchor.workspaceRoot, listing(anchor.workspaceRoot, node)), () => node.external.length > 0);
        const project = {
            root: dirname(node.file),
            name: node.name,
            metadata: { technologies: ['dotnet', node.language] },
            targets: aggregated(targets({ ...node, inputs: Array.dedupe(closure.flatMap(({ inputs }) => inputs)), test: node.test && hosted(node) }, solution(closure), listed), manifest, 'dotnet', anchor, publishing(node)),
            ...(releasable(node) && { release: { version: { versionActions: `${plugin.name}/release/version-actions`, versionActionsOptions: { manifest: basename(node.file), releases: Array.dedupeWith(carried(node), Equivalence.mapInput(Equivalence.String, Struct.get('unshipped'))) } } } }),
            ...(tags.length > 0 && { tags }),
        };
        const externalNodes = Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [external(reference), { type: 'nuget', name: external(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } }]);
        return [node.file, { projects: { [project.root]: project }, externalNodes }];
    });
};

const inferred = Effect.fnUntraced(function* (matched: Array.NonEmptyReadonlyArray<string>, { workspaceRoot }: CreateNodesContext) {
    const fs = yield* FileSystem.FileSystem;
    const host = yield* ready(workspaceRoot, matched);
    const sdks = Effect.fromOption(host).pipe(
        Effect.flatMap(fs.realPath),
        Effect.flatMap((real) => Effect.map(fs.readDirectory(join(dirname(real), 'sdk')), (versions) => [real, ...versions.toSorted()])),
        Effect.orElseSucceed(Array.empty<string>),
    );
    const pass = yield* caching<{ readonly sources: readonly string[]; readonly report: Report }, PlatformError.PlatformError>({
        name: 'dotnet.hash',
        modules: [import.meta.url, import.meta.resolve('#/targets')],
        depth: 2,
        keep: ({ report }) => report.failures.length === 0,
        extra: Effect.fnUntraced(function* ({ report: { nodes, probed, variables } }: { readonly report: Report }) {
            const [installed, present] = yield* Effect.all([sdks, Effect.forEach(probed, fs.exists, { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
            const files = Array.dedupe([ANALYZER, ...Array.cartesianWith([workspaceRoot], nodes.flatMap(Struct.get('restored')), join), ...nodes.flatMap(Struct.get('external'))]);
            const set = Record.fromEntries(Object.entries(env).map(([name, value]) => [name.toLowerCase(), value] as const));
            return [...installed, ...files.flatMap((file) => [relative(workspaceRoot, file), ...Array.fromNullishOr(hashFile(file))]), ...Array.zipWith(probed, present, (at, exists) => `${at} ${exists}`), ...variables.map((name) => `${name}=${set[name.toLowerCase()] ?? ''}`)];
        }),
    });
    const read = yield* Effect.result(
        Option.match(host, {
            onNone: () => Effect.succeed(Report.empty),
            onSome: () =>
                Effect.map(
                    pass.recall(
                        hashArray([...matched]),
                        Effect.map(analyzed(workspaceRoot, matched), (report) => ({
                            sources: Array.dedupe([...matched, SIDES, ...report.evaluated, ...report.nodes.flatMap(({ locks }) => locks), ...Record.values(report.solutions).flatMap(({ members, inputs, upgrade }) => [...members.filter(within), ...inputs, ...upgrade])]),
                            report,
                        })),
                    ),
                    Struct.get('report'),
                ),
        }),
    );
    const report = Result.getOrElse(read, () => Report.empty);
    yield* link(workspaceRoot, ({ projects }) => related(report, projects));
    yield* Effect.forEach(
        report.nodes.filter((node) => node.external.length > 0),
        (node) => {
            const at = listing(workspaceRoot, node);
            return Effect.flatMap(Effect.option(fs.readFileString(at)), (held) => (Option.contains(held, node.external.join('\n')) ? Effect.void : Effect.andThen(fs.makeDirectory(dirname(at), { recursive: true }), fs.writeFileString(at, node.external.join('\n')))));
        },
        { discard: true },
    );
    const manifests = yield* Effect.forEach(report.nodes, (node) => manifested(workspaceRoot, dirname(node.file)));
    const anchor = anchored(workspaceRoot);
    const solutions = yield* Effect.forEach(
        matched.filter((file) => SOLUTIONS.includes(extname(file))),
        Effect.fnUntraced(function* (file: string) {
            const root = dirname(file);
            const [named, manifest] = yield* Effect.all([Effect.option(Effect.flatMap(fs.readFileString(join(workspaceRoot, root, 'package.json')), Schema.decodeEffect(Named))), manifested(workspaceRoot, root)]);
            const { members, inputs, upgrade: feeds } = Record.get(report.solutions, file).pipe(Option.getOrElse(() => ({ members: [], inputs: [], upgrade: [] })));
            const declared = Array.dedupe([file, ...inputs, ...members.filter(within)]).map((at) => posix.join('{workspaceRoot}', at));
            const moved = ['dotnet', relative(join(workspaceRoot, root), ANALYZER), 'upgrade', basename(file)] as const;
            const cleared = ['dotnet', 'nuget', 'locals', 'global-packages', '--clear'] as const;
            const locked = ['dotnet', 'restore', basename(file), '--force-evaluate', '-p:RestoreLockedMode=false'] as const;
            const upgrade: TargetConfiguration = {
                executor: EXECUTORS.upgrade,
                options: { cwd: root, commands: [{ apply: moved, preview: [...moved, '--dry-run'], env: ENVIRONMENT }, { apply: cleared }, { apply: locked }] },
                inputs: [...Array.dedupe([...declared, ...feeds.map((at) => posix.join('{workspaceRoot}', at))]), { externalDependencies: [] }],
                metadata: {
                    description: `Moves each central package version ${basename(file)} projects read to the newest release its version range admits and its consumers' frameworks support with ${line(moved)}, then empties the global packages folder with ${line(cleared)} so the restore fetches only what the new lock files name, and rewrites lock files with ${line(locked)}`,
                    help: { command: 'dotnet restore --help', example: { options: { dryRun: true } } },
                },
            };
            const restored = ['dotnet', 'restore', basename(file), '--locked-mode'] as const;
            const restore: TargetConfiguration = {
                executor: 'nx:run-commands',
                options: { cwd: root, command: line(restored) },
                cache: true,
                inputs: [...declared, { runtime: 'dotnet --version' }, { externalDependencies: [] }],
                metadata: {
                    description: `Fails where a lock file of ${basename(file)} disagrees with the central package versions, project files, or NuGet settings its projects read, with ${line(restored)}, as task hashes reach a version change through lock files alone`,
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
                            ...(Option.isSome(named) ? {} : { name: basename(file, extname(file)) }),
                            metadata: { technologies: ['dotnet'] },
                            targets: aggregated({ upgrade: { dotnet: upgrade }, check: { 'dotnet-restore': restore }, clean: { nuget: clean } }, manifest, 'dotnet', anchor),
                        },
                    },
                },
            ] satisfies [string, CreateNodesResult];
        }),
    );
    const results = [...projected(report.nodes, manifests, anchor), ...solutions];
    const failures = [...read.pipe(Result.getFailure, Option.toArray).map((error): [null, Error] => [null, error]), ...report.failures.map(({ file, message }): [string, Error] => [file, new Cause.UnknownError(file, message)])];
    return yield* failures.length === 0 ? Effect.succeed(results) : Effect.fail(new AggregateCreateNodesError(failures, results));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    FILES,
    inferring(Schema.Struct({}), run, function* (matched, _, context) {
        return yield* Array.match(matched, {
            onEmpty: () => Effect.as(link(context.workspaceRoot, Function.constant([])), []),
            onNonEmpty: (files) => inferred(files, context),
        });
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
