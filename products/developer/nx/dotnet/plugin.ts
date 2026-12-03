import { hash } from 'node:crypto';
import { basename, dirname, extname, format, join, parse, posix, relative, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { type CreateNodesResultArray, DependencyType, hashArray, normalizePath, type ProjectGraphExternalNode, type RawProjectGraphDependency, readJsonFile } from '@nx/devkit';
import { combineGlobPatterns, emitPluginWorkerLog, hashFile, isCI, type PackageJson } from '@nx/devkit/internal';
import { globbed, within } from '@rasm/nx/files';
import { infer } from '@rasm/nx/inference';
import { line, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Duration, Effect, Equivalence, FileSystem, Function, Graph, Option, type PlatformError, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import which from 'which';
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

const restricted = (node: Node): readonly NodeJS.Platform[] => {
    const mapped = Array.getSomes(node.platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase())));
    const supported = Array.dedupe(mapped);
    return mapped.length === node.platforms.length && supported.length < Array.dedupe(Record.values(PLATFORMS)).length ? supported : [];
};

const hosted = (node: Node) => Array.isReadonlyArrayEmpty(restricted(node)) || restricted(node).includes(platform);

const republish = (workspaceRoot: string) => `${line(['dotnet', 'publish', relative(workspaceRoot, SOURCE), '--output', relative(workspaceRoot, dirname(ANALYZER))])} builds it`;

const ready = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const [host, present, sourced] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(ANALYZER), fs.exists(SOURCE)], { concurrency: 'unbounded' });
    const resolved = Result.fromNullishOr(host, () => 'no folder of PATH holds dotnet').pipe(Result.filterOrFail(Function.constant(present), () => `${relative(workspaceRoot, ANALYZER)} is absent, ${republish(workspaceRoot)}`));
    yield* Result.getFailure(resolved).pipe(
        Option.filter(() => matched.some((file) => PROJECTS.includes(extname(file)))),
        Option.map((reason) => Effect.sync(() => emitPluginWorkerLog('warn', `No MSBuild project of the workspace enters the graph, as ${reason}`))),
        Effect.transposeOption,
    );
    const changed = Effect.gen(function* () {
        const folder = normalizePath(relative(workspaceRoot, dirname(SOURCE)));
        const [text, compiled] = yield* Effect.all([fs.readFileString(SUMS), globbed(workspaceRoot, [posix.join(folder, '**/*.cs')])], { concurrency: 'unbounded' });
        const sums = text.split(/\r?\n/u).filter(String.isNonEmpty);
        const sources = Array.dedupe([...sums.map((row) => row.slice(row.indexOf(' ')).trim()), ...compiled.map((at) => posix.relative(folder, at))]);
        return yield* Effect.filter(sources, (at) => Effect.match(fs.readFile(join(dirname(SOURCE), at)), { onFailure: Function.constTrue, onSuccess: (bytes) => !sums.includes(`${hash('sha256', bytes).toUpperCase()}  ${at}`) }), { concurrency: 'unbounded' });
    });
    const newer = Result.isSuccess(resolved) && sourced ? yield* Effect.orElseSucceed(changed, () => [SUMS]) : [];
    return newer.length === 0 ? Result.getSuccess(resolved) : yield* new Cause.UnknownError(newer, `${relative(workspaceRoot, ANALYZER)} predates ${newer.map((at) => relative(workspaceRoot, resolve(dirname(SOURCE), at))).join(', ')}, ${republish(workspaceRoot)}`);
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
    const solutions = Record.map(report.solutions, ({ members, inputs, upgrade }) => ({ members: members.filter(within), inputs: inputs.filter((input) => known.has(input)), upgrade: upgrade.filter((input) => known.has(input)) }));
    return {
        ...report,
        sources: Array.dedupe([...matched, SIDES, ...report.evaluated, ...report.nodes.flatMap(({ locks }) => locks), ...Record.values(solutions).flatMap(({ members, inputs, upgrade }) => [...members, ...inputs, ...upgrade])]),
        solutions,
        nodes: report.nodes.map((node) => ({
            ...node,
            inputs: node.inputs.filter((input) => known.has(input)),
            loaded: node.loaded.filter((input) => known.has(input)),
            references: node.references.filter((reference) => reference.linked || Option.match(Record.get(placed, reference.root), { onNone: Function.constTrue, onSome: hosted })),
        })),
    };
});

const relate = (nodes: readonly Node[]): readonly RawProjectGraphDependency[] =>
    nodes.flatMap(({ file, references, packages, implicit }) => {
        const source = dirname(file);
        const pinned = Record.fromIterableWith(packages, (reference) => [reference.id, reference] as const);
        return [
            ...references.map((reference): RawProjectGraphDependency => ({ source, target: reference.root, ...(reference.declared === file && reference.linked ? { type: DependencyType.static, sourceFile: file } : { type: DependencyType.implicit }) })),
            ...[...implicit, ...packages.filter(({ direct }) => direct).map(external)].map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })),
            ...packages.flatMap((reference) => Array.getSomes(reference.dependencies.map((dependency) => Record.get(pinned, dependency))).map((target): RawProjectGraphDependency => ({ source: external(reference), target: external(target), type: DependencyType.static }))),
        ];
    });

const releasable = (node: Node) => node.versioned && (node.packable || node.publishable);

const listing = (workspaceRoot: string, node: Node) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'dotnet-external', `${hashArray([node.file])}.txt`);

const define = (nodes: readonly Node[], workspaceRoot: string) => {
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
    return nodes.map((node): CreateNodesResultArray[number] => {
        const closure = reached(referenced, node);
        const tags = [...restricted(node).map((supported) => `os:${supported}`), ...node.tags];
        const listed = Option.liftPredicate(relative(workspaceRoot, listing(workspaceRoot, node)), () => node.external.length > 0);
        const project = {
            name: node.name,
            metadata: { technologies: ['dotnet', node.language] },
            targets: targets({ ...node, inputs: Array.dedupe(closure.flatMap(({ inputs }) => inputs)), test: node.test && hosted(node) }, closure, listed),
            ...(releasable(node) && { release: { version: { versionActionsOptions: { manifest: basename(node.file), releases: Array.dedupeWith(carried(node), Equivalence.mapInput(Equivalence.String, Struct.get('unshipped'))) } } } }),
            ...(tags.length > 0 && { tags }),
        };
        const externalNodes = Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [external(reference), { type: 'nuget', name: external(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } }]);
        return [node.file, { projects: { [dirname(node.file)]: project }, externalNodes }];
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, FILES, Schema.Struct({}), function* (files, _, workspace) {
    if (Array.isReadonlyArrayEmpty(files)) {
        return [];
    }
    const { workspaceRoot } = workspace;
    const fs = yield* FileSystem.FileSystem;
    const host = yield* ready(workspaceRoot, files);
    const sdks = Effect.fromOption(host).pipe(
        Effect.flatMap(fs.realPath),
        Effect.flatMap((real) => Effect.map(fs.readDirectory(join(dirname(real), 'sdk')), (versions) => [real, ...versions.toSorted()])),
        Effect.orElseSucceed(Array.empty<string>),
    );
    const pass = yield* workspace.caching<Effect.Success<ReturnType<typeof analyze>>, PlatformError.PlatformError>({
        modules: [import.meta.url, import.meta.resolve('#/targets')],
        keep: ({ failures }) => failures.length === 0,
        extra: Effect.fnUntraced(function* ({ nodes, probed, variables }) {
            const [installed, present] = yield* Effect.all([sdks, Effect.forEach(probed, fs.exists, { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
            const read = Array.dedupe([ANALYZER, ...Array.cartesianWith([workspaceRoot], nodes.flatMap(Struct.get('restored')), join), ...nodes.flatMap(Struct.get('external'))]);
            const set = Record.fromEntries(Object.entries(env).map(([name, value]) => [name.toLowerCase(), value] as const));
            return [...installed, ...read.flatMap((file) => [relative(workspaceRoot, file), ...Array.fromNullishOr(hashFile(file))]), ...Array.zipWith(probed, present, (at, exists) => `${at} ${exists}`), ...variables.map((name) => `${name}=${set[name.toLowerCase()] ?? ''}`)];
        }),
    });
    const reports = yield* workspace.forEach(Option.toArray(host), () => pass.recall(hashArray([...files]), analyze(workspaceRoot, files)));
    const nodes = reports.flatMap(([, report]) => report.nodes);
    workspace.failures.push(...reports.flatMap(([, { failures }]) => failures).map(({ file, message }): [string, Error] => [file, new Cause.UnknownError(file, message)]));
    yield* workspace.link(() => relate(nodes));
    yield* Effect.forEach(
        nodes.filter((node) => node.external.length > 0),
        (node) => {
            const at = listing(workspaceRoot, node);
            return Effect.flatMap(Effect.option(fs.readFileString(at)), (held) => (Option.contains(held, node.external.join('\n')) ? Effect.void : Effect.andThen(fs.makeDirectory(dirname(at), { recursive: true }), fs.writeFileString(at, node.external.join('\n')))));
        },
        { discard: true },
    );
    const solutions = reports
        .flatMap(([, report]) => Record.toEntries(report.solutions))
        .map(([file, { members, inputs, upgrade }]): CreateNodesResultArray[number] => {
            const root = dirname(file);
            const solution = basename(file);
            const declared = Array.dedupe([file, ...inputs, ...members]).map((at) => posix.join('{workspaceRoot}', at));
            const moved = ['dotnet', relative(join(workspaceRoot, root), ANALYZER), 'upgrade', solution] as const;
            const locked = ['dotnet', 'restore', solution, '--force-evaluate', '-p:RestoreLockedMode=false'] as const;
            const command = line(['dotnet', 'restore', solution, '--locked-mode']);
            const purged = ['dotnet', 'nuget', 'locals', 'all', '--clear'] as const;
            return [
                file,
                {
                    projects: {
                        [root]: {
                            ...(UndefinedOr.liftThrowable(readJsonFile<PackageJson>)(join(workspaceRoot, root, 'package.json'))?.name === undefined && { name: basename(file, extname(file)) }),
                            metadata: { technologies: ['dotnet'] },
                            targets: {
                                'upgrade--dotnet': {
                                    options: { cwd: root, commands: [{ apply: moved, preview: [...moved, '--dry-run'], env: ENVIRONMENT }, { apply: locked }] },
                                    inputs: Array.dedupe([...declared, ...upgrade.map((at) => posix.join('{workspaceRoot}', at))]),
                                    metadata: {
                                        description: `Moves each central package version ${solution} projects read to the newest release its version range admits and its consumers' frameworks support with ${line(moved)}, then rewrites lock files with ${line(locked)}`,
                                        help: { command: 'dotnet restore --help', example: { options: { dryRun: true } } },
                                    },
                                },
                                'check--dotnet-restore': {
                                    command,
                                    options: { cwd: root },
                                    cache: true,
                                    inputs: [...declared, { runtime: 'dotnet --version' }],
                                    metadata: {
                                        description: `Fails where a lock file of ${solution} disagrees with the central package versions, project files, or NuGet settings its projects read, with ${command}, as task hashes reach a version change through lock files alone`,
                                        help: { command: 'dotnet restore --help', example: { args: ['--verbosity', 'detailed'] } },
                                    },
                                },
                                'clean--nuget': {
                                    configurations: { cache: { commands: [purged], cwd: root } },
                                    metadata: { description: `Under configuration cache, empties every NuGet local folder ${solution} reads, the global packages, HTTP cache, temp, and plugin cache, with ${line(purged)}`, help: { command: 'dotnet nuget locals --help', example: { args: [] } } },
                                },
                            },
                        },
                    },
                },
            ];
        });
    return [...define(nodes, workspaceRoot), ...solutions];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
