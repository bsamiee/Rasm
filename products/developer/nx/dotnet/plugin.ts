import { hash } from 'node:crypto';
import { basename, dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { DependencyType, escapeGlob, normalizePath, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { isCI, quoteShellArg } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { run } from '@rasm/process/run';
import { Array, Cause, Config, Duration, Effect, FileSystem, flow, Function, Graph, Option, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';
import which from 'which';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const PLATFORMS: Record.ReadonlyRecord<string, NodeJS.Platform> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const ALL_PLATFORMS = new Set(Record.values(PLATFORMS)).size;
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };
const ENVIRONMENT = { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1', DOTNET_DbgEnableMiniDump: '1', DOTNET_DbgMiniDumpType: '1', DOTNET_EnableCrashReport: '1', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const CONFIG_GLOB = '**/{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}';

// --- [MODELS] --------------------------------------------------------------------------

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
        ...Struct.Record(['yakCredential', 'nugetCredential'], Schema.optionalKey(Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9_]*$/u)))),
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

const formatExternalName = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;
const formatArgv = (argv: readonly string[]) => argv.map(quoteShellArg).join(' ');
const reach = <N, E>(graph: Graph.DirectedGraph<N, E>, index: number) => graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/*{${[...PROJECTS, '.slnx', '.sln'].join(',')}}`,
    options: Options,
    technology: 'dotnet',
    versionActions: true,
    dependencies: true,
    prepare: (_missed, context) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const publish = `${formatArgv(['dotnet', 'publish', context.relativize(SOURCE), '--output', context.relativize(dirname(ANALYZER))])} builds it`;
            const [dotnet, published, editable] = yield* Effect.all(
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
            return yield* Result.fromNullishOr(dotnet, () => 'dotnet absent').pipe(
                Result.filterOrFail(
                    () => published,
                    () => `${context.relativize(ANALYZER)} absent, ${publish}`,
                ),
                Result.match({
                    onFailure: (reason) => {
                        const error = new Cause.UnknownError(reason, `no MSBuild project: ${reason}`);
                        return Effect.when(
                            Config.Boolean('NX_DOTNET_REQUIRE_PROJECT_GRAPH').pipe(
                                Config.withDefault(false),
                                Effect.filterOrFail((required) => !required, Function.constant(error)),
                                Effect.andThen(Effect.logWarning(error.message)),
                            ),
                            Effect.succeed(context.configFiles.some((file) => PROJECTS.includes(posix.extname(file).toLowerCase()))),
                        ).pipe(Effect.as(undefined));
                    },
                    onSuccess: Effect.fnUntraced(function* (host) {
                        const sourceDir = dirname(SOURCE);
                        const folder = context.relativize(sourceDir);
                        const [sources, realHost] = yield* Effect.all(
                            [
                                Effect.when(
                                    Effect.all([fs.readFileString(CHECKSUM).pipe(Effect.orElseSucceed(() => '')), fs.glob('**/*.cs', { root: sourceDir }).pipe(Effect.orElseSucceed(Array.empty<string>))], { concurrency: 'unbounded' }).pipe(
                                        Effect.flatMap(([text, compiled]) => {
                                            const sums = new Set(text.split(/\r?\n/u).filter(String.isNonEmpty).map(normalizePath));
                                            const listed = Array.dedupe([basename(SOURCE), ...Array.flatMapNullishOr([...sums], (row) => / (?<path>.*)/u.exec(row)?.groups?.['path']?.trim()), ...compiled.map(normalizePath).filter((at) => !at.startsWith('obj/') && !at.startsWith('bin/'))]);
                                            return Effect.filter(listed, (at) => Effect.match(fs.readFile(join(sourceDir, at)), { onFailure: Function.constTrue, onSuccess: (bytes) => !sums.has(`${hash('sha256', bytes).toUpperCase()}  ${at}`) }), { concurrency: 'unbounded' }).pipe(
                                                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (modified) => new Cause.UnknownError(modified, `${context.relativize(ANALYZER)} predates ${modified.map((at) => context.relativize(join(sourceDir, at))).join(', ')}, ${publish}`)),
                                                Effect.as(listed),
                                            );
                                        }),
                                    ),
                                    Effect.succeed(editable),
                                ),
                                Effect.orElseSucceed(fs.realPath(host), () => host),
                            ],
                            { concurrency: 'unbounded' },
                        );
                        const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
                        yield* Config.option(Config.String('DOTNET_DbgMiniDumpName')).pipe(
                            Effect.flatMap(
                                flow(
                                    Option.map((at) => fs.makeDirectory(dirname(at), { recursive: true })),
                                    Effect.transposeOption,
                                ),
                            ),
                        );
                        const argv = ['dotnet', ANALYZER, context.workspaceRoot] as const;
                        const { stdout } = yield* run(argv, {
                            cwd: context.workspaceRoot,
                            env: ENVIRONMENT,
                            stdin: Stream.encodeText(Stream.make(context.configFiles.join('\n'))),
                            within: limit,
                        }).pipe(Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${formatArgv(argv)} ran past ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds`)));
                        const report = yield* Schema.decodeEffect(Report)(stdout).pipe(Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${context.relativize(ANALYZER)} report unreadable, ${publish}: ${error.message}`)));
                        const probed = Array.dedupe(report.probed.map((at) => context.relativize(at)).filter((at) => paths.isContained(at) && at !== '.'));
                        const manifests = Array.dedupe(report.nodes.map(({ file }) => posix.join(posix.dirname(file), 'manifest.yml')));
                        const tracked = new Set((yield* context.glob(Array.dedupe([...report.nodes.flatMap(({ inputs, testInputs }) => [...inputs, ...testInputs]), ...Record.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade]), ...probed, ...manifests]).map(escapeGlob))).flat());
                        const track = (files: readonly string[]) => files.filter((at) => tracked.has(at));
                        const yaks = Record.fromEntries(
                            Array.getSomes(
                                yield* Effect.forEach(
                                    track(manifests),
                                    (file) =>
                                        fs.readFileString(join(context.workspaceRoot, file)).pipe(
                                            Effect.map(
                                                flow(
                                                    Yaml.parse,
                                                    Result.getSuccess,
                                                    Option.flatMap(Schema.decodeUnknownOption(YakManifest)),
                                                    Option.map(({ name, version }) => [posix.dirname(file), { name, versioned: !version.startsWith('$') }] as const),
                                                ),
                                            ),
                                        ),
                                    { concurrency: 'unbounded' },
                                ),
                            ),
                        );
                        const located = report.nodes.map((node) => ({
                            ...node,
                            root: posix.dirname(node.file),
                            platforms: Option.all(node.platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase()))).pipe(
                                Option.map((list) => Array.dedupe(list).toSorted()),
                                Option.filter(({ length }) => length > 0 && length < ALL_PLATFORMS),
                            ),
                        }));
                        const foreign = new Set(located.filter(({ platforms }) => Option.exists(platforms, (supported) => !supported.includes(platform))).map(Struct.get('root')));
                        const nodes = located.map((node, index) => {
                            const yak = Option.fromUndefinedOr(yaks[node.root]);
                            return {
                                ...node,
                                index,
                                yak,
                                released: (node.versioned && (node.packable || node.publishable || Option.isSome(yak))) || Option.exists(yak, Struct.get('versioned')),
                                inputs: track(node.inputs),
                                testInputs: track(node.testInputs),
                                references: node.references.filter(({ linked, root }) => linked || !foreign.has(root)),
                                test: node.test && !foreign.has(node.root),
                                benchmarks: node.test || foreign.has(node.root) ? [] : node.benchmarks,
                            };
                        });
                        const roots = Record.fromIterableWith(nodes, (node) => [node.root, node] as const);
                        const references = Graph.fromSnapshot({
                            type: 'directed',
                            nodes: nodes.map((data) => ({ index: data.index, data })),
                            edges: nodes.flatMap((node) => Array.flatMapNullishOr(node.references, ({ root }) => roots[root]).map((data) => ({ source: node.index, target: data.index, data }))).map((edge, index) => ({ ...edge, index })),
                        });
                        const analyzer = context.relativize(dirname(ANALYZER));
                        return {
                            nodes: Record.fromIterableWith(nodes, (node) => [node.file, node] as const),
                            names: Record.fromIterableWith(nodes, (node) => [node.name, node.root] as const),
                            solutions: Record.map(report.solutions, ({ members, inputs, upgrade }) => ({ members: members.filter(paths.isContained), inputs: track(inputs), upgrade: track(upgrade) })),
                            failures: Record.fromIterableWith(report.failures, ({ file, message }) => [file, Effect.fail(new Cause.UnknownError(file, message))] as const),
                            references,
                            unreleased: Graph.mutate(references, (mutable) => {
                                Graph.filterEdges(mutable, ({ released }) => !released);
                            }),
                            replay: paths.isContained(analyzer) ? [{ fileset: posix.join('{workspaceRoot}', escapeGlob(analyzer), '*.{dll,json}'), includeIgnored: true }, posix.join('{workspaceRoot}', escapeGlob(posix.dirname(analyzer)), '**/*.cs')] : [],
                            evaluated: report.evaluated,
                            absent: probed.filter((at) => !tracked.has(at)),
                            environment: Array.dedupe(['PATH', 'DOTNET_ROOT', 'DOTNET_MULTILEVEL_LOOKUP', 'NX_DOTNET_REQUIRE_PROJECT_GRAPH', ...report.variables]),
                            installed: Array.dedupe([ANALYZER, CHECKSUM, host, realHost, ...Option.getOrElse(sources, Array.empty).map((at) => join(sourceDir, at))]),
                            analyzerSources: editable && paths.isContained(folder) ? [posix.join(escapeGlob(folder), '**/*.cs')] : [],
                        };
                    }),
                }),
            );
        }),
    nodes: (file, context, prepared) =>
        UndefinedOr.match(prepared, {
            onUndefined: Function.constUndefined,
            onDefined: (workspace) =>
                UndefinedOr.match(workspace.nodes[file], {
                    onUndefined: () =>
                        UndefinedOr.match(workspace.solutions[file], {
                            onUndefined: () => workspace.failures[file],
                            onDefined: ({ members, inputs, upgrade }) => {
                                const root = posix.dirname(file);
                                const solution = posix.basename(file);
                                const declared = Array.dedupe([file, ...inputs, ...members]).map((at) => posix.join('{workspaceRoot}', escapeGlob(at)));
                                const move = ['dotnet', normalizePath(relative(join(context.workspaceRoot, root), ANALYZER)), 'upgrade', solution] as const;
                                return {
                                    projects: {
                                        [root]: {
                                            name: context.readProjectName(root, posix.parse(file).name),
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
                                                        options: { cwd: root, commands: [{ apply: move, preview: [...move, '--dry-run'], env: ENVIRONMENT }, { apply: ['dotnet', 'restore', solution, '--force-evaluate', '-p:RestoreLockedMode=false'] }] },
                                                        inputs: Array.dedupe([...declared, ...upgrade.map((at) => posix.join('{workspaceRoot}', escapeGlob(at)))]),
                                                        metadata: { description: `Moves central package versions of ${solution} to the newest releases their ranges and consuming frameworks allow, then updates lock files` },
                                                    },
                                                },
                                            ],
                                        },
                                    },
                                    sources: Array.dedupe([CONFIG_GLOB, ...[file, posix.join(root, 'project.json'), posix.join(root, 'package.json'), ...members, ...inputs, ...upgrade, ...workspace.absent].map(escapeGlob), ...workspace.analyzerSources]),
                                    installed: workspace.installed,
                                    environment: workspace.environment,
                                };
                            },
                        }),
                    onDefined: (node) => {
                        const { options } = context;
                        const closure = reach(workspace.references, node.index);
                        const releases = Array.flatMapNullishOr(reach(workspace.unreleased, node.index), Struct.get('releases'));
                        const inputs = Array.dedupe(closure.flatMap(Struct.get('inputs')));
                        const verb = node.publishable ? 'publish' : 'build';
                        const hosted = node.testHost !== null;
                        const buildName = context.targetName('build');
                        const packName = context.targetName('pack');
                        const buildDependencies = [`^${buildName}`, ...(node.implicit.length > 0 ? [{ projects: [...node.implicit], target: 'build' }] : [])];
                        const readInputs = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [
                            ...rows,
                            ...[...(node.root === '.' ? [] : node.bases), ...(node.test ? [node.testResults] : [])]
                                .map((at) => posix.relative(node.root, at))
                                .filter((at) => at !== '' && paths.isContained(at))
                                .map((at) => `!${posix.join('{projectRoot}', escapeGlob(at), '**')}`),
                            { runtime: 'dotnet --version' },
                            ...Array.dedupe(node.environment).map((name) => ({ env: name })),
                            ...Array.dedupe(node.runtime)
                                .filter((runtime) => runtime !== 'dotnet --version')
                                .map((runtime) => ({ runtime })),
                            ...Array.dedupe(files).map((input) => posix.join('{workspaceRoot}', escapeGlob(input))),
                        ];
                        const configure = (settings: (mode: Node['evaluated']) => object) => ({
                            options: settings(node.evaluated),
                            configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), settings(mode)] as const),
                        });
                        const compile = (sources: string, command: (mode: Node['evaluated']) => object): TargetConfiguration => ({
                            executor: context.executor('build'),
                            ...configure((mode) => ({ project: node.file, ...command(mode) })),
                            cache: true,
                            inputs: readInputs(inputs, sources, '^default', context.platformInput, ...workspace.replay),
                        });
                        const selections = node.frameworks.length > 1 ? node.frameworks.map((framework) => ['--framework', framework] as const) : [[] as const];
                        const formatTemp = UndefinedOr.map(options.formatTempDir, (folder) => ({ directories: [folder], env: { TMPDIR: folder } }));
                        const formatInputs = readInputs(inputs, 'default', '^default');
                        const cleanPatterns = Array.dedupe([...node.bases, ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
                        const tracked = new Set([...workspace.evaluated, ...node.locks]);
                        const listings = Array.dedupe([...closure.flatMap((each) => [...each.inputs, ...each.testInputs]).filter((at) => !tracked.has(at)), ...releases.flatMap(({ shipped, unshipped }) => [shipped, unshipped])].map(escapeGlob));
                        const locked = Record.fromIterableWith(node.packages, (reference) => [reference.id, formatExternalName(reference)] as const);
                        return {
                            projects: {
                                [node.root]: {
                                    name: node.name,
                                    projectType: node.projectType,
                                    metadata: {
                                        technologies: ['dotnet', node.language, ...node.yak.pipe(Option.as('yak'), Option.toArray)],
                                        ...node.platforms.pipe(
                                            Option.map((supported) => ({ platforms: supported })),
                                            Option.getOrUndefined,
                                        ),
                                        ...(hosted && { host: node.testHost }),
                                    },
                                    ...(cleanPatterns.length > 0 && { clean: { patterns: cleanPatterns } }),
                                    ...(node.released && {
                                        release: {
                                            version: {
                                                versionActionsOptions: {
                                                    manifests: [...(node.versioned ? [posix.basename(node.file)] : []), ...(Option.exists(node.yak, Struct.get('versioned')) ? ['manifest.yml'] : [])],
                                                    releases,
                                                    ...node.yak.pipe(
                                                        Option.map(({ name }) => ({ yak: { name, ...(options.yakSource !== undefined && { source: options.yakSource }) } })),
                                                        Option.getOrUndefined,
                                                    ),
                                                },
                                            },
                                        },
                                    }),
                                    targets: [
                                        {
                                            verb: 'build',
                                            target: {
                                                ...compile('default', ({ configuration, outputs, published, documents }) => {
                                                    const modes = closure.map((each) => ({ file: each.file, platform: each.platform, configuration: (each.declared.find((mode) => mode.configuration.toLowerCase() === configuration.toLowerCase()) ?? each.evaluated).configuration }));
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
                                                options: { commands: selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', 'style', '--verify-no-changes', node.file, ...selection]), ...formatTemp },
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
                                                    ...formatTemp,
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
                                                      standalone: hosted,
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
                                                          inputs: readInputs(node.testInputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, { env: 'DOTNET_TEST_RUNNER' }),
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
                                                              commands: [{ command: ['dotnet', 'build', posix.basename(node.file), '--configuration', 'Release', '-warnAsError'], forwardAllArgs: false }, ...node.benchmarks.map((assembly) => ['dotnet', 'exec', posix.relative(node.root, assembly)])],
                                                              parallel: false,
                                                          },
                                                          cache: false,
                                                          parallelism: false,
                                                          dependsOn: buildDependencies,
                                                          inputs: readInputs(inputs, 'default', '^default', context.platformInput, ...workspace.replay),
                                                          metadata: { description: `Runs BenchmarkDotNet benchmarks of ${node.name}` },
                                                      },
                                                  },
                                              ]
                                            : []),
                                        ...Option.match(node.yak, {
                                            onNone: () =>
                                                node.packable
                                                    ? [
                                                          {
                                                              verb: 'pack',
                                                              release: node.released,
                                                              target: {
                                                                  ...compile('{projectRoot}/**/*', ({ configuration, packed }) => ({ command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(escapeGlob(packed || node.root), '*.nupkg')] })),
                                                                  dependsOn: [buildName],
                                                                  metadata: { description: `Packs ${node.name} into a NuGet package` },
                                                              } satisfies TargetConfiguration,
                                                          },
                                                          ...(node.released
                                                              ? [
                                                                    {
                                                                        name: 'nx-release-publish',
                                                                        target: {
                                                                            executor: context.nxExecutor('release-publish'),
                                                                            dependsOn: [packName],
                                                                            inputs: [{ dependentTasksOutputFiles: '**/[!.]*.nupkg' }],
                                                                            options: { commands: [`dotnet nuget push {args.file} --skip-duplicate --api-key "$${options.nugetCredential ?? 'NUGET_API_KEY'}"`], credentials: [options.nugetCredential ?? 'NUGET_API_KEY'] },
                                                                            metadata: { description: `Publishes ${node.name} NuGet packages` },
                                                                        } satisfies TargetConfiguration,
                                                                    },
                                                                ]
                                                              : []),
                                                      ]
                                                    : [],
                                            onSome: ({ name }) => [
                                                {
                                                    verb: 'pack',
                                                    technology: 'yak',
                                                    release: node.released,
                                                    target: {
                                                        executor: context.executor('yak-pack'),
                                                        ...configure((mode) => {
                                                            const outputPath = UndefinedOr.map(options.yakOutputPath, (at) => context.resolveOutput(at, node.root, node.name)) ?? (mode.packed || node.root);
                                                            return {
                                                                source: mode.published[0] ?? mode.outputs[0] ?? node.root,
                                                                outputPath,
                                                                platform: node.platforms.pipe(
                                                                    Option.map(Array.flatMapNullishOr((os) => YAK_PLATFORMS[os])),
                                                                    Option.filter(Predicate.isTupleOf(1)),
                                                                    Option.map(Array.headNonEmpty),
                                                                    Option.getOrElse(() => 'any'),
                                                                ),
                                                                outputs: [posix.join(escapeGlob(outputPath), '*.yak')],
                                                            };
                                                        }),
                                                        cache: true,
                                                        dependsOn: [buildName],
                                                        inputs: readInputs(inputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, { runtime: 'yak version' }),
                                                        metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                                                    } satisfies TargetConfiguration,
                                                },
                                                {
                                                    verb: 'install',
                                                    technology: 'yak',
                                                    target: {
                                                        executor: context.executor('yak-install'),
                                                        options: { name },
                                                        configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), {}] as const),
                                                        dependsOn: [packName],
                                                        inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                        metadata: { description: `Installs ${name} into Rhino through yak install` },
                                                    } satisfies TargetConfiguration,
                                                },
                                                ...(node.released
                                                    ? [
                                                          {
                                                              name: 'nx-release-publish',
                                                              technology: 'yak',
                                                              target: {
                                                                  executor: context.nxExecutor('release-publish'),
                                                                  dependsOn: [packName],
                                                                  inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                                  options: {
                                                                      commands: [`${(options.yakCredential ?? 'YAK_TOKEN') === 'YAK_TOKEN' ? '' : `YAK_TOKEN="$${options.yakCredential}" `}yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`],
                                                                      credentials: [options.yakCredential ?? 'YAK_TOKEN'],
                                                                  },
                                                                  metadata: { description: `Publishes ${name} .yak archives to the Rhino Yak server` },
                                                              } satisfies TargetConfiguration,
                                                          },
                                                      ]
                                                    : []),
                                            ],
                                        }),
                                    ],
                                },
                            },
                            externalNodes: Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [formatExternalName(reference), { type: 'nuget', name: formatExternalName(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } }]),
                            edges: [
                                ...node.references.map((reference): RawProjectGraphDependency => ({ source: node.root, target: reference.root, ...(reference.declared === node.file && reference.linked ? { type: DependencyType.static, sourceFile: node.file } : { type: DependencyType.implicit }) })),
                                ...[...node.implicit, ...node.testPackages].map((name): RawProjectGraphDependency => ({ source: node.root, target: workspace.names[name] ?? name, type: DependencyType.implicit })),
                                ...node.packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source: node.root, target: formatExternalName(reference), type: DependencyType.implicit })),
                                ...node.packages.flatMap((reference) => Array.flatMapNullishOr(reference.dependencies, (id) => locked[id]).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
                            ],
                            sources: Array.dedupe([CONFIG_GLOB, ...[file, ...workspace.evaluated, ...node.locks, ...closure.flatMap((each) => [each.file, posix.join(each.root, 'manifest.yml')]), ...workspace.absent].map(escapeGlob), ...workspace.analyzerSources]),
                            ...(listings.length > 0 && { listings }),
                            installed: Array.dedupe([...workspace.installed, ...node.restored.map((at) => resolve(context.workspaceRoot, at))]),
                            environment: workspace.environment,
                        };
                    },
                }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
