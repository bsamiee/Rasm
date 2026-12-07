import { hash } from 'node:crypto';
import { basename, dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { DependencyType, escapeGlob, normalizePath, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { isCI, quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { run } from '@rasm/process/run';
import { Array, Cause, Config, Duration, Effect, FileSystem, Function, Graph, Match, Option, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';
import which from 'which';

// --- [TYPES] ---------------------------------------------------------------------------

interface YakInfo {
    readonly name: string;
    readonly version: string;
    readonly derived: boolean;
}

interface AnalyzedSolution {
    readonly members: readonly string[];
    readonly inputs: readonly string[];
    readonly upgrade: readonly string[];
}

interface AnalyzedWorkspace {
    readonly nodesByFile: ReadonlyMap<string, { readonly node: Node; readonly index: number }>;
    readonly rootsByName: ReadonlyMap<string, string>;
    readonly solutions: Record.ReadonlyRecord<string, AnalyzedSolution>;
    readonly yaks: ReadonlyMap<string, YakInfo>;
    readonly references: Graph.DirectedGraph<Node, Node>;
    readonly unreleased: Graph.DirectedGraph<Node, Node>;
    readonly failures: ReadonlyMap<string, Cause.UnknownError>;
    readonly replay: NonNullable<TargetConfiguration['inputs']>;
    readonly evaluated: readonly string[];
    readonly absentProbed: readonly string[];
    readonly variables: readonly string[];
    readonly installed: readonly string[];
    readonly analyzerSources: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS = ['.csproj', '.fsproj', '.vbproj'] as const;
const PROJECT_EXTENSIONS: ReadonlySet<string> = new Set(PROJECTS);
const PLATFORMS: Record.ReadonlyRecord<string, NodeJS.Platform> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const ALL_PLATFORMS = new Set(Record.values(PLATFORMS)).size;
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };
const ENVIRONMENT = { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1', DOTNET_DbgEnableMiniDump: '1', DOTNET_DbgMiniDumpType: '1', DOTNET_EnableCrashReport: '1', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;
const CONFIG_GLOB = '**/{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}';
const HOST_ENV = ['PATH', 'DOTNET_ROOT', 'DOTNET_MULTILEVEL_LOOKUP', 'NX_DOTNET_REQUIRE_PROJECT_GRAPH'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const EnvVarName = Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9_]*$/u));

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(
            [
                'buildTargetName',
                'checkTargetName',
                'fixTargetName',
                'testTargetName',
                'testHostTargetName',
                'benchTargetName',
                'packTargetName',
                'installTargetName',
                'cleanTargetName',
                'attachTargetName',
                'checkDotnetTargetName',
                'upgradeTargetName',
                'upgradeDotnetTargetName',
                'formatTempDir',
                'yakOutputPath',
                'yakSource',
            ],
            Schema.optionalKey(Schema.NonEmptyString),
        ),
        ...Struct.Record(['yakCredential', 'nugetCredential'], Schema.optionalKey(EnvVarName)),
    }),
) {}

const Mode = Schema.Struct({
    configuration: Schema.String,
    outputs: Schema.Array(Schema.String),
    published: Schema.Array(Schema.String),
    documents: Schema.Array(Schema.String),
    packed: Schema.String,
    testFrameworks: Schema.Array(Schema.String),
});

class Node extends Schema.Opaque<Node>()(
    Schema.Struct({
        file: Schema.String,
        name: Schema.String,
        projectType: Schema.Literals(['application', 'library']),
        language: Schema.String,
        platform: Schema.String,
        frameworks: Schema.Array(Schema.String),
        test: Schema.Boolean,
        testHost: Schema.NullOr(Schema.String),
        benchmarks: Schema.Array(Schema.String),
        packable: Schema.Boolean,
        publishable: Schema.Boolean,
        versioned: Schema.Boolean,
        evaluated: Mode,
        declared: Schema.Array(Mode),
        references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean })),
        inputs: Schema.Array(Schema.String),
        testInputs: Schema.Array(Schema.String),
        bases: Schema.Array(Schema.String),
        packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
        locks: Schema.Array(Schema.String),
        restored: Schema.Array(Schema.String),
        assetsFile: Schema.String,
        testResults: Schema.String,
        platforms: Schema.Array(Schema.String),
        implicit: Schema.Array(Schema.String),
        testPackages: Schema.Array(Schema.String),
        environment: Schema.Array(Schema.String),
        runtime: Schema.Array(Schema.String),
        releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
    }),
) {}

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

const YakManifest = Schema.Struct({
    name: Schema.NonEmptyString,
    version: Schema.NonEmptyString,
    authors: Schema.Array(Schema.String),
    description: Schema.String,
});

// --- [SERVICES] ------------------------------------------------------------------------

const ANALYZER = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
const SOURCE = format({ dir: dirname(dirname(ANALYZER)), name: parse(ANALYZER).name, ext: '.csproj' });
const CHECKSUM = format({ dir: dirname(ANALYZER), name: parse(ANALYZER).name, ext: '.sha256' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isVersioned = (node: Node, yak: YakInfo | undefined): boolean => (node.versioned && (node.packable || node.publishable || yak !== undefined)) || (yak !== undefined && !yak.derived);
const formatExternalName = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;
const formatArgv = (argv: readonly string[]) => argv.map(quoteShellArg).join(' ');
const describePublish = (context: createPlugin<Options>) => `${formatArgv(['dotnet', 'publish', context.relativize(SOURCE), '--output', context.relativize(dirname(ANALYZER))])} builds it`;

const findPlatforms = ({ platforms }: Node) =>
    Option.all(platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase()))).pipe(
        Option.map((list) => Array.dedupe(list).toSorted()),
        Option.filter(({ length }) => length > 0 && length < ALL_PLATFORMS),
    );

const yakPlatform = (platforms: Option.Option<readonly NodeJS.Platform[]>): 'mac' | 'win' | 'any' =>
    Option.match(platforms, {
        onNone: () => 'any',
        onSome: (supported) => {
            const mapped = Array.getSomes(supported.map((os) => Record.get(YAK_PLATFORMS, os)));
            return mapped.length === 1 ? (mapped[0] ?? 'any') : 'any';
        },
    });

const listAnalyzerSources = (fs: FileSystem.FileSystem, context: createPlugin<Options>, sourceDir: string, folder: string, insideWorkspace: boolean, editable: boolean) =>
    Match.value({ editable, insideWorkspace }).pipe(
        Match.when({ editable: false }, () => Effect.succeed(Array.empty<string>())),
        Match.when({ insideWorkspace: false }, () =>
            fs.glob('**/*.cs', { root: sourceDir }).pipe(
                Effect.map((entries) => entries.map(normalizePath).filter((at) => !at.startsWith('obj/') && !at.startsWith('bin/'))),
                Effect.orElseSucceed(Array.empty<string>),
            ),
        ),
        Match.orElse(() =>
            Effect.tryPromise({
                try: () => context.multiGlob([posix.join(escapeGlob(folder), '**/*.cs')]),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to list analyzer sources under ${folder}`),
            }).pipe(Effect.map(([matched = []]) => matched.map((at) => posix.relative(folder, at)))),
        ),
    );

const reportMissingHost = Effect.fnUntraced(function* (context: createPlugin<Options>, reason: string) {
    const hasProjects = context.configFiles.some((file) => PROJECT_EXTENSIONS.has(posix.extname(file).toLowerCase()));
    const required = hasProjects ? yield* Config.Boolean('NX_DOTNET_REQUIRE_PROJECT_GRAPH').pipe(Config.withDefault(false)) : false;
    const message = `no MSBuild project: ${reason}`;
    const report = () => (required ? Effect.fail(new Cause.UnknownError(reason, message)) : Effect.logWarning(message));
    yield* hasProjects ? report() : Effect.void;
    return Option.none<{ readonly installed: readonly string[]; readonly sources: readonly string[] }>();
});

const verifyAnalyzerHost = Effect.fnUntraced(function* (fs: FileSystem.FileSystem, context: createPlugin<Options>, host: string, editable: boolean) {
    const sourceDir = dirname(SOURCE);
    const folder = context.relativize(sourceDir);
    const insideWorkspace = context.isContained(folder);
    const [text, compiled, realHost] = yield* Effect.all([Effect.orElseSucceed(fs.readFileString(CHECKSUM), () => ''), listAnalyzerSources(fs, context, sourceDir, folder, insideWorkspace, editable), Effect.orElseSucceed(fs.realPath(host), () => host)], { concurrency: 'unbounded' });
    const sums = text.split(/\r?\n/u).filter(String.isNonEmpty).map(normalizePath);
    const sumSet = new Set(sums);
    const listed = sums.flatMap((row) => {
        const space = row.indexOf(' ');
        return space === -1 ? [] : [row.slice(space).trim()];
    });
    const sources = editable ? Array.dedupe([basename(SOURCE), ...listed, ...compiled.map(normalizePath)]) : [];
    const changes = yield* Effect.filter(sources, (at) => Effect.match(fs.readFile(join(sourceDir, at)), { onFailure: Function.constTrue, onSuccess: (bytes) => !sumSet.has(`${hash('sha256', bytes).toUpperCase()}  ${at}`) }), { concurrency: 'unbounded' });
    return yield* Array.match(changes, {
        onNonEmpty: (modified) => Effect.fail(new Cause.UnknownError(modified, `${context.relativize(ANALYZER)} predates ${modified.map((at) => context.relativize(join(sourceDir, at))).join(', ')}, ${describePublish(context)}`)),
        onEmpty: () =>
            Effect.succeedSome<{ readonly installed: readonly string[]; readonly sources: readonly string[] }>({
                installed: Array.dedupe([ANALYZER, CHECKSUM, host, realHost, ...sources.map((at) => join(sourceDir, at))]),
                sources: editable && insideWorkspace ? [posix.join(escapeGlob(folder), '**/*.cs')] : [],
            }),
    });
});

const locateHost = Effect.fnUntraced(function* (context: createPlugin<Options>) {
    const fs = yield* FileSystem.FileSystem;
    const [host, published, editable] = yield* Effect.all(
        [
            Effect.tryPromise({
                try: () => which('dotnet', { nothrow: true }),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate dotnet on PATH'),
            }),
            fs.exists(ANALYZER),
            fs.exists(SOURCE),
        ],
        { concurrency: 'unbounded' },
    );
    return yield* Option.fromNullishOr(published ? host : null).pipe(
        Option.match({
            onNone: () => reportMissingHost(context, host === null ? 'dotnet absent' : `${context.relativize(ANALYZER)} absent, ${describePublish(context)}`),
            onSome: (resolvedHost) => verifyAnalyzerHost(fs, context, resolvedHost, editable),
        }),
    );
});

const parseYakManifest = (text: string): Option.Option<YakInfo> =>
    Yaml.parse(text).pipe(
        Result.getSuccess,
        Option.flatMap(Schema.decodeUnknownOption(YakManifest)),
        Option.map(({ name, version }): YakInfo => ({ name, version, derived: version.startsWith('$') })),
    );

const evaluateAnalyzerReport = Effect.fnUntraced(function* (context: createPlugin<Options>, located: { readonly installed: readonly string[]; readonly sources: readonly string[] }) {
    const { workspaceRoot, configFiles, isContained } = context;
    const argv = ['dotnet', ANALYZER, workspaceRoot] as const;
    const timeout = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const [fs, limit, dumps] = yield* Effect.all([FileSystem.FileSystem, timeout, Config.option(Config.String('DOTNET_DbgMiniDumpName'))]);
    yield* Option.match(dumps, { onNone: () => Effect.void, onSome: (at) => fs.makeDirectory(dirname(at), { recursive: true }) });
    const { stdout } = yield* run(argv, {
        cwd: workspaceRoot,
        env: ENVIRONMENT,
        stdin: Stream.encodeText(Stream.make(configFiles.join('\n'))),
        within: limit,
    }).pipe(Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${formatArgv(argv)} ran past ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds`)));
    const report = yield* Schema.decodeEffect(Report)(stdout).pipe(Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${context.relativize(ANALYZER)} report unreadable, ${describePublish(context)}: ${error.message}`)));
    const read = Array.dedupe([...report.nodes.flatMap(({ inputs, testInputs }) => [...inputs, ...testInputs]), ...Record.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])]);
    const probedInside = Array.dedupe(
        report.probed.flatMap((at) => {
            const rel = context.relativize(at);
            return isContained(rel) && rel !== '.' ? [rel] : [];
        }),
    );
    const yakCandidates = Array.dedupe(report.nodes.map((node) => posix.join(posix.dirname(node.file), 'manifest.yml')));
    const queryPaths = Array.dedupe([...read, ...probedInside, ...yakCandidates]);
    const tracked = new Set(
        queryPaths.length === 0
            ? []
            : (yield* Effect.tryPromise({
                  try: () => context.multiGlob(queryPaths.map(escapeGlob)),
                  catch: (cause) => new Cause.UnknownError(cause, `Failed to resolve tracked workspace paths under ${workspaceRoot}`),
              })).flat(),
    );
    const track = (paths: readonly string[]) => paths.filter((at) => tracked.has(at));
    const absentProbed = probedInside.filter((at) => !tracked.has(at));
    const yakEntries = yield* Effect.forEach(
        yakCandidates.filter((at) => tracked.has(at)),
        (file) => Effect.map(fs.readFileString(join(workspaceRoot, file)), (text) => [posix.dirname(file), parseYakManifest(text)] as const),
        { concurrency: 'unbounded' },
    );
    const yaks = new Map(yakEntries.flatMap(([root, info]) => Option.match(info, { onNone: () => [], onSome: (value) => [[root, value] as const] })));
    const solutions = Record.map(report.solutions, ({ members, inputs, upgrade }) => ({
        members: members.filter(isContained),
        inputs: track(inputs),
        upgrade: track(upgrade),
    }));
    const foreign = new Set(report.nodes.filter((node) => Option.exists(findPlatforms(node), (supported) => !supported.includes(platform))));
    const foreignRoots = new Set([...foreign].map(({ file }) => posix.dirname(file)));
    const nodes = report.nodes.map((node) => ({
        ...node,
        inputs: track(node.inputs),
        testInputs: track(node.testInputs),
        references: node.references.filter(({ linked, root }) => linked || !foreignRoots.has(root)),
        test: node.test && !foreign.has(node),
        benchmarks: node.test || foreign.has(node) ? [] : node.benchmarks,
    }));
    const nodesByFile = new Map(nodes.map((node, index) => [node.file, { node, index }] as const));
    const rootsByName = new Map(nodes.map((node) => [node.name, posix.dirname(node.file)] as const));
    const locatedNodes = Record.fromEntries(nodes.map((data, target) => [posix.dirname(data.file), { target, data }] as const));
    const references = Graph.fromSnapshot({
        type: 'directed',
        nodes: nodes.map((data, index) => ({ index, data })),
        edges: nodes.flatMap((node, source) => Array.getSomes(node.references.map(({ root }) => Record.get(locatedNodes, root))).map((edge) => ({ ...edge, source }))).map((edge, index) => ({ ...edge, index })),
    });
    const analyzer = context.relativize(dirname(ANALYZER));
    const replay: NonNullable<TargetConfiguration['inputs']> = isContained(analyzer) ? [{ fileset: posix.join('{workspaceRoot}', escapeGlob(analyzer), '*.{dll,json}'), includeIgnored: true }, posix.join('{workspaceRoot}', escapeGlob(posix.dirname(analyzer)), '**/*.cs')] : [];
    const unreleased = Graph.mutate(references, (mutable) => {
        Graph.filterEdges(mutable, (each) => !isVersioned(each, yaks.get(posix.dirname(each.file))));
    });
    const failures = new Map(report.failures.map(({ file, message }) => [file, new Cause.UnknownError(file, message)] as const));
    return {
        nodesByFile,
        rootsByName,
        solutions,
        yaks,
        references,
        unreleased,
        failures,
        replay,
        evaluated: report.evaluated,
        absentProbed,
        variables: report.variables,
        installed: located.installed,
        analyzerSources: located.sources,
    } satisfies AnalyzedWorkspace;
});

const analyze = (context: createPlugin<Options>) =>
    locateHost(context).pipe(
        Effect.flatMap(
            Option.match({
                onNone: () => Effect.succeedNone,
                onSome: (located) => Effect.asSome(evaluateAnalyzerReport(context, located)),
            }),
        ),
    );

const reach = (graph: Graph.DirectedGraph<Node, Node>, index: number): readonly Node[] => graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable);

const buildNodeEdges = (node: Node, rootsByName: ReadonlyMap<string, string>): readonly RawProjectGraphDependency[] => {
    const source = posix.dirname(node.file);
    const locked = Record.fromIterableWith(node.packages, (reference) => [reference.id, formatExternalName(reference)] as const);
    return [
        ...node.references.map((reference): RawProjectGraphDependency => ({ source, target: reference.root, ...(reference.declared === node.file && reference.linked ? { type: DependencyType.static, sourceFile: node.file } : { type: DependencyType.implicit }) })),
        ...[...node.implicit, ...node.testPackages].map((name): RawProjectGraphDependency => ({ source, target: rootsByName.get(name) ?? name, type: DependencyType.implicit })),
        ...node.packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source, target: formatExternalName(reference), type: DependencyType.implicit })),
        ...node.packages.flatMap((reference) => Array.getSomes(reference.dependencies.map((id) => Record.get(locked, id))).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
    ];
};

const inferTargets = (node: Node, closure: readonly Node[], yak: YakInfo | undefined, platforms: Option.Option<readonly NodeJS.Platform[]>, replay: NonNullable<TargetConfiguration['inputs']>, context: createPlugin<Options>) => {
    const { options } = context;
    const versioned = isVersioned(node, yak);
    const inputs = Array.dedupe(closure.flatMap(Struct.get('inputs')));
    const root = posix.dirname(node.file);
    const verb = node.publishable ? 'publish' : 'build';
    const hosted = node.testHost !== null;
    const reports = posix.relative(root, node.testResults);
    const buildName = context.targetName('build');
    const packName = context.targetName('pack');
    const buildDependencies = [`^${buildName}`, ...(node.implicit.length > 0 ? [{ projects: [...node.implicit], target: 'build' }] : [])];
    const readInputs = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [
        ...rows,
        ...node.bases.flatMap((base) => {
            const rel = posix.relative(root, base);
            return root !== '.' && rel !== '' && context.isContained(rel) ? [`!${posix.join('{projectRoot}', escapeGlob(rel), '**')}`] : [];
        }),
        ...(node.test && reports !== '' && context.isContained(reports) ? [`!${posix.join('{projectRoot}', escapeGlob(reports), '**')}`] : []),
        { runtime: 'dotnet --version' },
        ...Array.dedupe(node.environment).map((name) => ({ env: name })),
        ...Array.dedupe(node.runtime)
            .filter((runtime) => runtime !== 'dotnet --version')
            .map((runtime) => ({ runtime })),
        ...Array.dedupe(files).map((input) => posix.join('{workspaceRoot}', escapeGlob(input))),
    ];
    const configure = (buildOptions: (mode: Node['evaluated']) => object) => ({
        options: buildOptions(node.evaluated),
        configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), buildOptions(mode)] as const),
    });
    const compileInputs = (sources: string) => readInputs(inputs, sources, '^default', PLATFORM_INPUT, ...replay);
    const compile = (sources: string, buildRun: (mode: Node['evaluated']) => object): TargetConfiguration => ({
        executor: context.executor('build'),
        ...configure((mode) => ({ project: node.file, ...buildRun(mode) })),
        cache: true,
        inputs: compileInputs(sources),
    });
    const selections = node.frameworks.length > 1 ? node.frameworks.map((framework) => ['--framework', framework] as const) : [[] as const];
    const formatEnv = options.formatTempDir === undefined ? undefined : { TMPDIR: options.formatTempDir };
    const formatDirectories = options.formatTempDir === undefined ? undefined : [options.formatTempDir];
    const formatInputs = readInputs(inputs, 'default', '^default');
    const configuredYakDir = UndefinedOr.map(options.yakOutputPath, (at) => context.resolveOutput(at, root, node.name));
    const packDir = (mode: Node['evaluated']) => configuredYakDir ?? (mode.packed === '' ? root : mode.packed);
    const yakSource = options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`;
    const yakCredential = options.yakCredential ?? 'YAK_TOKEN';
    const yakPush = yakCredential === 'YAK_TOKEN' ? `yak push {args.file}${yakSource}` : `YAK_TOKEN="$${yakCredential}" yak push {args.file}${yakSource}`;
    const nugetCredential = options.nugetCredential ?? 'NUGET_API_KEY';
    const nugetTargets = () => [
        {
            verb: 'pack',
            release: versioned,
            target: {
                ...compile('{projectRoot}/**/*', ({ configuration, packed }) => ({ command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(escapeGlob(packed === '' ? root : packed), '*.nupkg')] })),
                dependsOn: [buildName],
                metadata: { description: `Packs ${node.name} into a NuGet package` },
            } satisfies TargetConfiguration,
        },
        ...(versioned
            ? [
                  {
                      name: 'nx-release-publish',
                      target: {
                          executor: context.nxExecutor('release-publish'),
                          dependsOn: [packName],
                          inputs: [{ dependentTasksOutputFiles: '**/[!.]*.nupkg' }],
                          options: { commands: [`dotnet nuget push {args.file} --skip-duplicate --api-key "$${nugetCredential}"`], credentials: [nugetCredential] },
                          metadata: { description: `Publishes ${node.name} NuGet packages` },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
    ];
    const packaging = () =>
        Option.fromUndefinedOr(yak).pipe(
            Option.match({
                onSome: (yakManifest) => [
                    {
                        verb: 'pack',
                        technology: 'yak',
                        release: versioned,
                        target: {
                            executor: context.executor('yak-pack'),
                            ...configure((mode) => {
                                const outputPath = packDir(mode);
                                return { source: mode.published[0] ?? mode.outputs[0] ?? root, outputPath, platform: yakPlatform(platforms), outputs: [posix.join(escapeGlob(outputPath), '*.yak')] };
                            }),
                            cache: true,
                            dependsOn: [buildName],
                            inputs: readInputs(inputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, PLATFORM_INPUT, { runtime: 'yak version' }),
                            metadata: { description: `Packs ${yakManifest.name} into a Rhino Yak archive` },
                        } satisfies TargetConfiguration,
                    },
                    {
                        verb: 'install',
                        technology: 'yak',
                        target: {
                            executor: context.executor('yak-install'),
                            options: { name: yakManifest.name },
                            configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), {}] as const),
                            dependsOn: [packName],
                            inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                            metadata: { description: `Installs ${yakManifest.name} into Rhino through yak install` },
                        } satisfies TargetConfiguration,
                    },
                    ...(versioned
                        ? [
                              {
                                  name: 'nx-release-publish',
                                  technology: 'yak',
                                  target: {
                                      executor: context.nxExecutor('release-publish'),
                                      dependsOn: [packName],
                                      inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                      options: { commands: [yakPush], credentials: [yakCredential] },
                                      metadata: { description: `Publishes ${yakManifest.name} .yak archives to the Rhino Yak server` },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : []),
                ],
                onNone: () => (node.packable ? nugetTargets() : []),
            }),
        );

    return [
        {
            verb: 'build',
            target: {
                ...compile('default', ({ configuration, outputs, published, documents }) => {
                    const modes = closure.map((each) => ({ ...each, configuration: (each.declared.find((mode) => mode.configuration.toLowerCase() === configuration.toLowerCase()) ?? each.evaluated).configuration }));
                    return {
                        command: [verb, '--configuration', configuration],
                        outputs: [...outputs.map(escapeGlob), ...published.map(escapeGlob), ...documents],
                        solution: modes.every((mode) => mode.configuration === configuration) ? {} : Record.fromIterableWith(modes, (mode) => [mode.file, `${mode.configuration}|${mode.platform}`] as const),
                    };
                }),
                dependsOn: buildDependencies,
                metadata: { description: `Runs dotnet ${verb} on ${node.name}` },
            },
        },
        {
            verb: 'check',
            merge: true,
            target: {
                executor: context.nxExecutor('run'),
                options: {
                    commands: selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', 'style', '--verify-no-changes', node.file, ...selection]),
                    ...(formatDirectories !== undefined && { directories: formatDirectories }),
                    ...(formatEnv !== undefined && { env: formatEnv }),
                },
                cache: true,
                dependsOn: [buildName],
                inputs: formatInputs,
                metadata: { description: `Verifies code style formatting of ${node.name}` },
            },
        },
        {
            verb: 'fix',
            merge: true,
            target: {
                executor: context.nxExecutor('run'),
                options: {
                    commands: (
                        [
                            ['format', 'style'],
                            ['format', 'analyzers'],
                        ] as const
                    ).flatMap((command) => selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', ...command, node.file, ...selection])),
                    ...(formatDirectories !== undefined && { directories: formatDirectories }),
                    ...(formatEnv !== undefined && { env: formatEnv }),
                },
                dependsOn: [buildName],
                parallelism: false,
                inputs: formatInputs,
                metadata: { description: `Applies dotnet format style and analyzer fixes to ${node.name}` },
            },
        },
        ...(node.test
            ? [
                  {
                      verb: hosted ? 'test-host' : 'test',
                      ...(hosted && { standalone: true }),
                      target: {
                          executor: context.executor('test'),
                          ...configure(({ configuration, testFrameworks }) => ({
                              project: node.file,
                              configuration,
                              resultsDirectory: node.testResults,
                              frameworks: testFrameworks,
                              ...(String.isNonEmpty(node.assetsFile) && { assetsFile: node.assetsFile }),
                          })),
                          dependsOn: [buildName, ...(node.testPackages.length > 0 ? [{ projects: [...node.testPackages], target: packName }] : [])],
                          cache: !hosted,
                          parallelism: !hosted,
                          inputs: readInputs(node.testInputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, PLATFORM_INPUT, { env: 'DOTNET_TEST_RUNNER' }),
                          outputs: [],
                          metadata: { description: `Runs ${hosted ? `${node.testHost} host ` : ''}tests of ${node.name}` },
                      },
                  },
              ]
            : []),
        ...(node.benchmarks.length > 0
            ? [
                  {
                      verb: 'bench',
                      standalone: true,
                      target: {
                          executor: 'nx:run-commands',
                          options: {
                              cwd: '{projectRoot}',
                              commands: [{ command: ['dotnet', 'build', posix.basename(node.file), '--configuration', 'Release', '-warnAsError'], forwardAllArgs: false }, ...node.benchmarks.map((assembly) => ['dotnet', 'exec', posix.relative(root, assembly)])],
                              parallel: false,
                          },
                          cache: false,
                          parallelism: false,
                          dependsOn: buildDependencies,
                          inputs: compileInputs('default'),
                          metadata: { description: `Runs BenchmarkDotNet benchmarks of ${node.name}` },
                      },
                  },
              ]
            : []),
        ...packaging(),
    ];
};

const buildProjectNode = (file: string, { node, index }: { readonly node: Node; readonly index: number }, data: AnalyzedWorkspace, options: Options, context: createPlugin<Options>, environment: readonly string[]) => {
    const { workspaceRoot } = context;
    const root = posix.dirname(node.file);
    const yak = data.yaks.get(root);
    const platforms = findPlatforms(node);
    const versioned = isVersioned(node, yak);
    const manifests = [...(node.versioned ? [posix.basename(node.file)] : []), ...(yak !== undefined && !yak.derived ? ['manifest.yml'] : [])];
    const cleanPatterns = Array.dedupe([...node.bases, ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
    const closure = reach(data.references, index);
    const releases = reach(data.unreleased, index).flatMap(({ releases: tracking }) => Array.fromNullishOr(tracking));
    const targets = inferTargets(node, closure, yak, platforms, data.replay, context);
    const externalNodes = Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [formatExternalName(reference), { type: 'nuget', name: formatExternalName(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } }]);
    const literalSources = [file, ...data.evaluated, ...node.locks, ...closure.flatMap((each) => [each.file, posix.join(posix.dirname(each.file), 'manifest.yml')]), ...data.absentProbed].map(escapeGlob);
    const sources = Array.dedupe([CONFIG_GLOB, ...literalSources, ...data.analyzerSources]);
    const trackedSources = new Set([...data.evaluated, ...node.locks]);
    const listings = Array.dedupe([...closure.flatMap((each) => [...each.inputs, ...each.testInputs]).filter((at) => !trackedSources.has(at)), ...releases.flatMap(({ shipped, unshipped }) => [shipped, unshipped])].map(escapeGlob));
    const installed = Array.dedupe([...data.installed, ...node.restored.map((at) => resolve(workspaceRoot, at))]);
    return {
        projects: {
            [root]: {
                name: node.name,
                projectType: node.projectType,
                metadata: {
                    technologies: ['dotnet', node.language, ...(yak === undefined ? [] : ['yak'])],
                    ...Option.match(platforms, { onNone: () => ({}), onSome: (supported) => ({ platforms: [...supported] }) }),
                    ...(node.testHost !== null && { host: node.testHost }),
                },
                ...(cleanPatterns.length > 0 && { clean: { patterns: cleanPatterns } }),
                ...(versioned && {
                    release: {
                        version: {
                            versionActionsOptions: {
                                manifests,
                                releases,
                                ...(yak !== undefined && { yak: { name: yak.name, ...(options.yakSource !== undefined && { source: options.yakSource }) } }),
                            },
                        },
                    },
                }),
                targets,
            },
        },
        externalNodes,
        edges: buildNodeEdges(node, data.rootsByName),
        sources,
        ...(listings.length > 0 && { listings }),
        installed,
        environment,
    };
};

const buildSolutionNode = (file: string, { members, inputs, upgrade }: AnalyzedSolution, data: AnalyzedWorkspace, context: createPlugin<Options>, environment: readonly string[]) => {
    const { workspaceRoot } = context;
    const root = posix.dirname(file);
    const solution = posix.basename(file);
    const solutionName = context.readProjectName(root, posix.parse(file).name);
    const declared = Array.dedupe([file, ...inputs, ...members]).map((at) => posix.join('{workspaceRoot}', escapeGlob(at)));
    const move = ['dotnet', normalizePath(relative(join(workspaceRoot, root), ANALYZER)), 'upgrade', solution] as const;
    const restore = ['dotnet', 'restore', solution, '--force-evaluate', '-p:RestoreLockedMode=false'] as const;
    const sources = Array.dedupe([CONFIG_GLOB, ...[file, posix.join(root, 'project.json'), posix.join(root, 'package.json'), ...members, ...inputs, ...upgrade, ...data.absentProbed].map(escapeGlob), ...data.analyzerSources]);
    return {
        projects: {
            [root]: {
                name: solutionName,
                clean: { cacheCommands: [{ command: ['dotnet', 'nuget', 'locals', 'all', '--clear'] as const, cwd: root }] },
                targets: [
                    {
                        verb: 'check',
                        tool: 'dotnet',
                        target: {
                            executor: 'nx:run-commands',
                            options: { command: ['dotnet', 'restore', solution, '--locked-mode'], cwd: root },
                            cache: true,
                            inputs: [...declared, { runtime: 'dotnet --version' }],
                            metadata: { description: `Verifies locked NuGet restore for ${solution}` },
                        },
                    },
                    {
                        verb: 'upgrade',
                        tool: 'dotnet',
                        target: {
                            executor: context.nxExecutor('upgrade'),
                            options: { cwd: root, commands: [{ apply: move, preview: [...move, '--dry-run'], env: ENVIRONMENT }, { apply: restore }] },
                            inputs: Array.dedupe([...declared, ...upgrade.map((at) => posix.join('{workspaceRoot}', escapeGlob(at)))]),
                            metadata: { description: `Moves central package versions of ${solution} to the newest releases their ranges and consuming frameworks allow, then updates lock files` },
                        },
                    },
                ],
            },
        },
        sources,
        installed: data.installed,
        environment,
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/*{${[...PROJECTS, '.slnx', '.sln'].join(',')}}`,
    options: Options,
    technology: 'dotnet',
    versionActions: true,
    dependencies: true,
    prepare: (_missed, _options, context) => analyze(context),
    nodes: (file, options, context, prepared: Option.Option<AnalyzedWorkspace>) =>
        Option.match(prepared, {
            onNone: () => undefined,
            onSome: (data) =>
                Option.fromUndefinedOr(data.failures.get(file)).pipe(
                    Option.match({
                        onSome: Effect.fail,
                        onNone: () => {
                            const environment = Array.dedupe([...HOST_ENV, ...data.variables]);
                            return Option.fromUndefinedOr(data.nodesByFile.get(file)).pipe(
                                Option.map((entry) => buildProjectNode(file, entry, data, options, context, environment)),
                                Option.orElse(() => Option.map(Record.get(data.solutions, file), (solutionEntry) => buildSolutionNode(file, solutionEntry, data, context, environment))),
                                Option.getOrUndefined,
                            );
                        },
                    }),
                ),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
