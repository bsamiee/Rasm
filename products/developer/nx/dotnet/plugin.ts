import { hash } from 'node:crypto';
import { basename, dirname, extname, format, join, parse, posix, relative, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { type CreateNodesResultArray, DependencyType, hashArray, normalizePath, type ProjectConfiguration, type ProjectGraphExternalNode, type RawProjectGraphDependency, readJsonFile } from '@nx/devkit';
import { emitPluginWorkerLog, isCI, type PackageJson } from '@nx/devkit/internal';
import { globFiles, isWorkspacePath } from '@rasm/nx/files';
import { infer } from '@rasm/nx/inference';
import { joinShellArgs, spawn } from '@rasm/nx/runtime';
import { Array, Cause, Config, Duration, Effect, Equal, FileSystem, Function, Graph, Option, Record, Schema, Stream, String, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import which from 'which';
import { Node, targets } from '#/targets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS = ['.csproj', '.fsproj', '.vbproj'];
const SETTINGS = '**/{*.props,*.targets,global.json,Directory.Build.rsp,nuget.config,NuGet.config,NuGet.Config}';
const PLATFORMS: Readonly<Record<string, NodeJS.Platform>> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const ENVIRONMENT = { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1', DOTNET_DbgEnableMiniDump: '1', DOTNET_DbgMiniDumpType: '1', DOTNET_EnableCrashReport: '1', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const ANALYZER = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatExternalName = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;

const findPlatforms = ({ platforms }: Node) =>
    Option.all(platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase()))).pipe(
        Option.map(Array.dedupe),
        Option.filter(({ length }) => length > 0 && length < new Set(Object.values(PLATFORMS)).size),
    );

const describePublish = (workspaceRoot: string) => `${joinShellArgs(['dotnet', 'publish', relative(workspaceRoot, SOURCE), '--output', relative(workspaceRoot, dirname(ANALYZER))])} builds it`;

const locateHost = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const [host, published, editable] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(ANALYZER), fs.exists(SOURCE)], { concurrency: 'unbounded' });
    if (host === null || !published) {
        const reason = host === null ? 'no folder of PATH holds dotnet' : `${relative(workspaceRoot, ANALYZER)} is absent, ${describePublish(workspaceRoot)}`;
        const warning = Effect.sync(() => emitPluginWorkerLog('warn', `No MSBuild project of the workspace enters the graph, as ${reason}`));
        yield* Effect.when(warning, Effect.succeed(matched.some((file) => PROJECTS.includes(extname(file)))));
        return Option.none<string>();
    }
    const folder = normalizePath(relative(workspaceRoot, dirname(SOURCE)));
    const [text, compiled] = yield* Effect.all([Effect.orElseSucceed(fs.readFileString(SUMS), () => ''), globFiles(workspaceRoot, [posix.join(folder, '**/*.cs')])], { concurrency: 'unbounded' });
    const sums = text.split(/\r?\n/u).filter(String.isNonEmpty).map(normalizePath);
    const sources = editable ? Array.dedupe([basename(SOURCE), ...sums.map((row) => row.slice(row.indexOf(' ')).trim()), ...compiled.map((at) => posix.relative(folder, at))]) : [];
    const changes = yield* Effect.filter(sources, (at) => Effect.match(fs.readFile(join(dirname(SOURCE), at)), { onFailure: Function.constTrue, onSuccess: (bytes) => !sums.includes(`${hash('sha256', bytes).toUpperCase()}  ${at}`) }), { concurrency: 'unbounded' });
    return changes.length === 0 ? Option.some(host) : yield* new Cause.UnknownError(changes, `${relative(workspaceRoot, ANALYZER)} predates ${changes.map((at) => relative(workspaceRoot, join(dirname(SOURCE), at))).join(', ')}, ${describePublish(workspaceRoot)}`);
});

const analyze = Effect.fnUntraced(function* (workspaceRoot: string, matched: readonly string[]) {
    const argv = ['dotnet', ANALYZER, workspaceRoot] as const;
    const timeout = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const [fs, limit, dumps] = yield* Effect.all([FileSystem.FileSystem, timeout, Config.option(Config.String('DOTNET_DbgMiniDumpName'))]);
    yield* Effect.forEach(Option.toArray(dumps), (at) => fs.makeDirectory(dirname(at), { recursive: true }), { discard: true });
    const report = yield* spawn(argv, { cwd: workspaceRoot, env: ENVIRONMENT, stdin: Stream.encodeText(Stream.make(matched.join('\n'))), detached: undefined, forceKillAfter: '100 millis' }).pipe(
        Effect.timeoutOrElse({ duration: limit, orElse: () => new Cause.UnknownError(limit, `${CommandLine.display(argv)} ran past ${Duration.format(limit)}, set NX_DOTNET_PROJECT_GRAPH_TIMEOUT to a higher count of seconds`) }),
        Effect.flatMap(Schema.decodeEffect(Report)),
        Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${CommandLine.display(argv)} printed a report this plugin cannot read, as ${relative(workspaceRoot, ANALYZER)} predates the plugin, ${describePublish(workspaceRoot)}`)),
    );
    const tracked = new Set(yield* globFiles(workspaceRoot, Array.dedupe([...report.nodes.flatMap(({ inputs }) => inputs), ...Object.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])])));
    const track = (paths: readonly string[]) => paths.filter((at) => tracked.has(at));
    const solutions = Record.map(report.solutions, ({ members, inputs, upgrade }) => ({ members: members.filter(isWorkspacePath), inputs: track(inputs), upgrade: track(upgrade) }));
    const foreign = report.nodes.filter((node) => Option.exists(findPlatforms(node), (supported) => !supported.includes(platform)));
    const foreignRoots = new Set(foreign.map(({ file }) => dirname(file)));
    const nodes = report.nodes.map((node) => ({
        ...node,
        inputs: track(node.inputs),
        loaded: track(node.loaded),
        references: node.references.filter(({ linked, root }) => linked || !foreignRoots.has(root)),
        test: node.test && !foreign.includes(node),
        versioned: node.versioned && (node.packable || node.publishable),
        tags: [...Option.getOrElse(findPlatforms(node), Array.empty<NodeJS.Platform>).map((os) => `os:${os}`), ...node.tags],
    }));
    const sources = Array.dedupe([...matched, SETTINGS, ...report.evaluated, ...nodes.flatMap(({ locks }) => locks), ...Object.values(solutions).flatMap(({ members, inputs, upgrade }) => [...members, ...inputs, ...upgrade])]);
    const installed = Array.dedupe([ANALYZER, ...nodes.flatMap((node) => [...node.restored, ...node.external].map((at) => resolve(workspaceRoot, at)))]);
    return { ...report, nodes, solutions, sources, installed };
});

const findDependencies = (nodes: readonly Node[], projects: Readonly<Record<string, ProjectConfiguration>>): readonly RawProjectGraphDependency[] =>
    nodes.flatMap(({ file, references, packages, implicit }) => {
        const source = dirname(file);
        const locked = Record.fromIterableWith(packages, (reference) => [reference.id, formatExternalName(reference)] as const);
        return [
            ...references.map((reference): RawProjectGraphDependency => ({ source, target: reference.root, ...(reference.declared === file && reference.linked ? { type: DependencyType.static, sourceFile: file } : { type: DependencyType.implicit }) })),
            ...[...implicit.flatMap((name) => Array.fromNullishOr(projects[name]?.root)), ...packages.filter(({ direct }) => direct).map(formatExternalName)].map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })),
            ...packages.flatMap((reference) => Array.getSomes(reference.dependencies.map((id) => Record.get(locked, id))).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
        ];
    });

const locateStdinPaths = (workspaceRoot: string, { file }: Node) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'dotnet-external', `${hashArray([file])}.txt`);

const defineProjects = (nodes: readonly Node[], workspaceRoot: string) => {
    const located = Record.fromEntries(nodes.map((data, target) => [dirname(data.file), { target, data }] as const));
    const references = Graph.fromSnapshot({
        type: 'directed',
        nodes: nodes.map((data, index) => ({ index, data })),
        edges: nodes.flatMap((node, source) => Array.getSomes(node.references.map(({ root }) => Record.get(located, root))).map((edge) => ({ ...edge, source }))).map((edge, index) => ({ ...edge, index })),
    });
    const unreleased = Graph.mutate(references, (mutable) => {
        Graph.filterEdges(mutable, ({ versioned }) => !versioned);
    });
    const reach = (graph: typeof references, index: number) => graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable);
    return nodes.map((node, index): CreateNodesResultArray[number] => {
        const closure = reach(references, index);
        const paths = Option.liftPredicate(relative(workspaceRoot, locateStdinPaths(workspaceRoot, node)), () => node.external.length > 0);
        const project = {
            name: node.name,
            metadata: { technologies: ['dotnet', node.language] },
            targets: targets({ ...node, inputs: Array.dedupe(closure.flatMap(({ inputs }) => inputs)) }, closure, paths),
            ...(node.versioned && { release: { version: { versionActionsOptions: { manifest: basename(node.file), releases: reach(unreleased, index).flatMap(({ releases }) => Array.fromNullishOr(releases)) } } } }),
            ...(node.tags.length > 0 && { tags: [...node.tags] }),
        };
        const externalNodes = Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [formatExternalName(reference), { type: 'nuget', name: formatExternalName(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } }]);
        return [node.file, { projects: { [dirname(node.file)]: project }, externalNodes }];
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, `**/*{${[...PROJECTS, '.slnx', '.sln'].join(',')}}`, Schema.Struct({}), function* (files, _, workspace) {
    const { workspaceRoot } = workspace;
    const fs = yield* FileSystem.FileSystem;
    const host = Array.isReadonlyArrayEmpty(files) ? Option.none() : yield* locateHost(workspaceRoot, files);
    if (Option.isNone(host)) {
        return [];
    }
    const sdks = fs.realPath(host.value).pipe(
        Effect.flatMap((real) => Effect.map(fs.readDirectory(join(dirname(real), 'sdk')), (versions) => [real, ...versions.toSorted()])),
        Effect.orElseSucceed(Array.empty<string>),
    );
    const pass = yield* workspace.caching<Effect.Success<ReturnType<typeof analyze>>>({
        modules: [import.meta.filename, '#/targets'],
        keep: ({ failures }) => failures.length === 0,
        extra: Effect.fnUntraced(function* ({ probed, variables }) {
            const [hosts, exist] = yield* Effect.all([sdks, Effect.forEach(probed, fs.exists, { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
            const set = Record.fromEntries(Object.entries(env).map(([name, value]) => [name.toLowerCase(), value] as const));
            return [...files, ...hosts, ...Array.zipWith(probed, exist, (at, exists) => `${at} ${exists}`), ...variables.map((name) => `${name}=${set[name.toLowerCase()] ?? ''}`)];
        }),
    });
    const { nodes, failures, solutions } = yield* pass.recall('msbuild', analyze(workspaceRoot, files));
    workspace.failures.push(...failures.map(({ file, message }): [string, Error] => [file, new Cause.UnknownError(file, message)]));
    yield* workspace.link(({ projects }) => findDependencies(nodes, projects));
    yield* Effect.forEach(
        nodes.filter((node) => node.external.length > 0),
        (node) => {
            const [at, paths] = [locateStdinPaths(workspaceRoot, node), node.external.join('\n')];
            const write = Effect.andThen(fs.makeDirectory(dirname(at), { recursive: true }), fs.writeFileString(at, paths));
            return fs.readFileString(at).pipe(
                Effect.filterOrFail(Equal.equals(paths)),
                Effect.catch(() => write),
            );
        },
        { discard: true },
    );
    const restores = Record.collect(solutions, (file, { members, inputs, upgrade }): CreateNodesResultArray[number] => {
        const root = dirname(file);
        const solution = basename(file);
        const declared = Array.dedupe([file, ...inputs, ...members]).map((at) => posix.join('{workspaceRoot}', at));
        const move = ['dotnet', relative(join(workspaceRoot, root), ANALYZER), 'upgrade', solution] as const;
        const restore = ['dotnet', 'restore', solution, '--force-evaluate', '-p:RestoreLockedMode=false'] as const;
        const command = joinShellArgs(['dotnet', 'restore', solution, '--locked-mode']);
        const purge = ['dotnet', 'nuget', 'locals', 'all', '--clear'] as const;
        return [
            file,
            {
                projects: {
                    [root]: {
                        name: UndefinedOr.liftThrowable(readJsonFile<PackageJson>)(join(workspaceRoot, root, 'package.json'))?.name ?? parse(file).name,
                        metadata: { technologies: ['dotnet'] },
                        targets: {
                            'upgrade--dotnet': {
                                options: { cwd: root, commands: [{ apply: move, preview: [...move, '--dry-run'], env: ENVIRONMENT }, { apply: restore }] },
                                inputs: Array.dedupe([...declared, ...upgrade.map((at) => posix.join('{workspaceRoot}', at))]),
                                metadata: {
                                    description: `Moves each central package version ${solution} projects read to the newest release its version range admits and its consumers' frameworks support with ${joinShellArgs(move)}, then rewrites lock files with ${joinShellArgs(restore)}`,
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
                                configurations: { cache: { commands: [purge], cwd: root } },
                                metadata: { description: `Under configuration cache, empties every NuGet local folder ${solution} reads, the global packages, HTTP cache, temp, and plugin cache, with ${joinShellArgs(purge)}`, help: { command: 'dotnet nuget locals --help', example: { args: [] } } },
                            },
                        },
                    },
                },
            },
        ];
    });
    return [...defineProjects(nodes, workspaceRoot), ...restores];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
