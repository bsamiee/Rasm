import { dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { DependencyType, escapeGlob, normalizePath, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { isCI, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Duration, Effect, FileSystem, Graph, Option, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const PLATFORMS: Record.ReadonlyRecord<string, NodeJS.Platform> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };
const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const ENVIRONMENT = { DOTNET_ROLL_FORWARD_TO_PRERELEASE: '1', DOTNET_DbgEnableMiniDump: '1', DOTNET_DbgMiniDumpType: '1', DOTNET_EnableCrashReport: '1', DOTNET_EnableDiagnostics_IPC: '0' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['formatTempDir', 'yakOutputPath', 'yakSource', 'benchOutputPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Record.map({ yakCredential: 'YAK_TOKEN', nugetCredential: 'NUGET_API_KEY' }, (fallback) => Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9_]*$/u)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
    }),
) {}

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents', 'testFrameworks'], Schema.Array(Schema.String)) });

class Node extends Schema.Opaque<Node>()(
    Schema.Struct({
        ...Struct.Record(['file', 'name', 'language', 'platform', 'assetsFile', 'testResults', 'targetExt'], Schema.String),
        ...Struct.Record(['test', 'packable', 'publishable', 'versioned'], Schema.Boolean),
        ...Struct.Record(['frameworks', 'inputs', 'testInputs', 'bases', 'locks', 'restored', 'platforms', 'implicit', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
        projectType: Schema.Literals(['application', 'library']),
        testHost: Schema.NullOr(Schema.String),
        benchHost: Schema.NullOr(Schema.String),
        benchmarks: Schema.Array(Schema.Struct(Struct.Record(['configuration', 'framework', 'platform'], Schema.String))),
        evaluated: Mode,
        declared: Schema.Array(Mode),
        references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean })),
        packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
        releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
    }),
) {}

const Report = Schema.fromJsonString(
    Schema.Struct({
        nodes: Schema.Array(Node),
        solutions: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['members', 'inputs', 'upgrade'], Schema.Array(Schema.String)))),
        failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
        ...Struct.Record(['evaluated', 'probed', 'variables'], Schema.Array(Schema.String)),
    }),
);

const ChecksumRow = Schema.TemplateLiteralParser([Schema.String.check(Schema.isPattern(/^[\dA-F]{64}$/u)), '  ', Schema.String]);

// --- [SERVICES] ------------------------------------------------------------------------

const ANALYZER = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
const SOURCE = format({ dir: dirname(dirname(ANALYZER)), name: parse(ANALYZER).name, ext: '.csproj' });
const CHECKSUM = format({ dir: dirname(ANALYZER), name: parse(ANALYZER).name, ext: '.sha256' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatExternalName = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;
const reach = <N, E>(graph: Graph.DirectedGraph<N, E>, index: number) => graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/*{${[...PROJECTS, '.slnx', '.sln'].join(',')}}`,
    options: Options,
    technology: 'dotnet',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot } = context;
        const [fs, { default: which }, { run }, { hash }, { CommandLine }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('which')), Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('node:crypto')), Effect.promise(() => import('effect/process'))], {
            concurrency: 'unbounded',
        });
        const publish = CommandLine.display(['dotnet', 'publish', context.relativize(SOURCE), '--output', context.relativize(dirname(ANALYZER))]);
        const [dotnet, hasAnalyzer, editable] = yield* Effect.all(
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
        const results = yield* Result.fromNullishOr(dotnet, () => 'dotnet absent').pipe(
            Result.filterOrFail(
                () => hasAnalyzer,
                () => `${context.relativize(ANALYZER)} absent, ${publish} builds it`,
            ),
            Result.match({
                onFailure: (reason) => {
                    const error = new Cause.UnknownError(reason, `no MSBuild project: ${reason}`);
                    return (
                        context.configFiles.some((file) => PROJECTS.includes(posix.extname(file).toLowerCase()))
                            ? Config.option(Config.Boolean('NX_DOTNET_REQUIRE_PROJECT_GRAPH')).pipe(
                                  Effect.flatMap(
                                      Option.match({
                                          onNone: () => Effect.logWarning(error.message),
                                          onSome: (required) => (required ? Effect.fail(error) : Effect.void),
                                      }),
                                  ),
                              )
                            : Effect.void
                    ).pipe(Effect.as(Record.fromIterableWith(context.configFiles, (file) => [file, () => ({ sources: [escapeGlob(file), escapeGlob(context.relativize(ANALYZER))], executables: ['dotnet'], environment: ['NX_DOTNET_REQUIRE_PROJECT_GRAPH'] })])));
                },
                onSuccess: Effect.fnUntraced(function* (host) {
                    const sourceDir = dirname(SOURCE);
                    const folder = context.relativize(sourceDir);
                    const sources = yield* editable
                        ? Effect.gen(function* () {
                              const at = (file: string) => context.relativize(join(sourceDir, file));
                              const [text, compiled] = yield* Effect.all([fs.readFileString(CHECKSUM).pipe(Effect.orElseSucceed(() => '')), fs.glob('**/*.cs', { root: sourceDir }).pipe(Effect.orElseSucceed(Array.empty<string>))], { concurrency: 'unbounded' });
                              const recorded = Record.fromEntries(Array.filterMap(Array.fromIterable(String.linesIterator(text)), (row) => Result.map(Schema.decodeUnknownResult(ChecksumRow)(row), ([digest, , path]) => [at(normalizePath(path)), digest] as const)));
                              const files = Array.dedupe([
                                  context.relativize(SOURCE),
                                  ...Record.keys(recorded),
                                  ...compiled
                                      .map(normalizePath)
                                      .filter((file) => !file.startsWith('obj/') && !file.startsWith('bin/'))
                                      .map(at),
                              ]);
                              yield* NxWorkspace.refuseStale({ artifact: context.relativize(ANALYZER), rebuild: publish, files, recorded, digest: (file) => Effect.map(fs.readFile(resolve(workspaceRoot, file)), (bytes) => hash('sha256', bytes).toUpperCase()) });
                              return files;
                          })
                        : Effect.succeed(Array.empty<string>());
                    const realHost = yield* Effect.orElseSucceed(fs.realPath(host), () => host);
                    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
                    yield* Config.option(Config.String('DOTNET_DbgMiniDumpName')).pipe(Effect.map(Option.toArray), Effect.flatMap(Effect.forEach((at) => fs.makeDirectory(dirname(at), { recursive: true }), { discard: true })));
                    const argv = ['dotnet', ANALYZER, workspaceRoot] as const;
                    const { stdout } = yield* run(argv, {
                        cwd: workspaceRoot,
                        env: ENVIRONMENT,
                        stdin: Stream.encodeText(Stream.make(context.configFiles.join('\n'))),
                        within: limit,
                    }).pipe(Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${CommandLine.display(argv)} ran past ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds`)));
                    const report = yield* Schema.decodeEffect(Report)(stdout).pipe(Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${context.relativize(ANALYZER)} report unreadable, ${publish} builds it: ${error.message}`)));
                    const probed = Array.dedupe(report.probed.map((at) => context.relativize(at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
                    const tracked = new Set((yield* context.glob(Array.dedupe([...report.nodes.flatMap(({ inputs, testInputs }) => [...inputs, ...testInputs]), ...Record.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade]), ...probed]).map(escapeGlob))).flat());
                    const track = (files: readonly string[]) => files.filter((at) => tracked.has(at));
                    const located = report.nodes.map((node) => ({
                        ...node,
                        root: posix.dirname(node.file),
                        platforms: Option.all(node.platforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase()))).pipe(
                            Option.map((list) => Array.dedupe(list)),
                            Option.filter(Array.isReadonlyArrayNonEmpty<NodeJS.Platform>),
                        ),
                    }));
                    const foreign = new Set(located.filter(({ platforms }) => Option.exists(platforms, (supported) => !supported.includes(platform))).map(Struct.get('root')));
                    const nodes = located.map((node, index) => ({
                        ...node,
                        index,
                        yak: node.publishable && YAK_EXTENSIONS.has(node.targetExt),
                        released: node.versioned && (node.packable || node.publishable),
                        inputs: track(node.inputs),
                        testInputs: track(node.testInputs),
                        references: node.references.filter(({ linked, root }) => linked || !foreign.has(root)),
                        test: node.test && !foreign.has(node.root),
                        benchmarks: node.test || foreign.has(node.root) ? [] : node.benchmarks.filter(({ platform: target }) => target === '' || PLATFORMS[target.toLowerCase()] === platform),
                    }));
                    const roots = Record.fromIterableWith(nodes, (node) => [node.root, node] as const);
                    const names = Record.fromIterableWith(nodes, (node) => [node.name, node.root] as const);
                    const references = Graph.fromSnapshot({
                        type: 'directed',
                        nodes: nodes.map((data) => ({ index: data.index, data })),
                        edges: nodes.flatMap((node) => Array.flatMapNullishOr(node.references, ({ root }) => roots[root]).map((data) => ({ source: node.index, target: data.index, data }))).map((edge, index) => ({ ...edge, index })),
                    });
                    const unreleased = Graph.mutate(references, (mutable) => {
                        Graph.filterEdges(mutable, ({ released }) => !released);
                    });
                    const analyzer = context.relativize(dirname(ANALYZER));
                    const replay = NxWorkspace.isContained(analyzer) ? [{ fileset: NxWorkspace.fileset(analyzer, '*.{dll,json}'), includeIgnored: true }, NxWorkspace.fileset(posix.dirname(analyzer), '**/*.cs')] : [];
                    const absent = probed.filter((at) => !tracked.has(at));
                    const stamps = {
                        installed: Array.dedupe([ANALYZER, CHECKSUM, host, realHost, ...(NxWorkspace.isContained(folder) ? [] : sources.map((at) => resolve(workspaceRoot, at)))]),
                        executables: ['dotnet'],
                        environment: Array.dedupe(['DOTNET_ROOT', 'DOTNET_MULTILEVEL_LOOKUP', 'NX_DOTNET_REQUIRE_PROJECT_GRAPH', ...report.variables]),
                    };
                    const stamped = (atRoot: string, files: readonly string[]) => ({
                        ...stamps,
                        sources: Array.dedupe([
                            ...NxWorkspace.ancestorsOrSelf(atRoot).map((at) => posix.join(escapeGlob(at), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}')),
                            ...[...files, ...absent.filter((at) => atRoot === '.' || at === atRoot || at.startsWith(`${atRoot}/`) || NxWorkspace.ancestors(posix.join(atRoot, 'project.json')).includes(posix.dirname(at)))].map(escapeGlob),
                            ...(editable && NxWorkspace.isContained(folder) ? [posix.join(escapeGlob(folder), '**/*.cs')] : []),
                        ]),
                    });
                    return {
                        ...Record.fromIterableWith(report.failures, ({ file, message }) => [file, () => Effect.fail(new Cause.UnknownError(file, message))] as const),
                        ...Record.map(report.solutions, (stated, file) => () => {
                            const members = stated.members.filter(NxWorkspace.isContained);
                            const inputs = track(stated.inputs);
                            const upgrade = track(stated.upgrade);
                            const root = posix.dirname(file);
                            const solution = posix.basename(file);
                            const declared = Array.dedupe([file, ...inputs, ...members]).map((at) => NxWorkspace.fileset(at));
                            const move = ['dotnet', normalizePath(relative(join(workspaceRoot, root), ANALYZER)), 'upgrade', solution] as const;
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
                                            context.upgrade({
                                                options: { cwd: root, commands: [{ apply: move, preview: [...move, '--dry-run'], env: ENVIRONMENT }, { apply: ['dotnet', 'restore', solution, '--force-evaluate', '-p:RestoreLockedMode=false'] }] },
                                                inputs: Array.dedupe([...declared, ...upgrade.map((at) => NxWorkspace.fileset(at))]),
                                                description: `Moves central package versions of ${solution} to the newest releases their ranges and consuming frameworks allow, then updates lock files`,
                                            }),
                                        ],
                                    },
                                },
                                ...stamped(root, [file, ...members, ...inputs, ...upgrade]),
                            };
                        }),
                        ...Record.fromIterableWith(nodes, (node) => [
                            node.file,
                            () => {
                                const closure = reach(references, node.index);
                                const releases = Array.flatMapNullishOr(reach(unreleased, node.index), Struct.get('releases'));
                                const inputs = Array.dedupe(closure.flatMap(Struct.get('inputs')));
                                const build = node.publishable ? 'publish' : 'build';
                                const hosted = node.testHost !== null;
                                const runtimeHost = node.testHost ?? node.benchHost;
                                const buildName = context.targetName('build');
                                const packName = context.targetName('pack');
                                const buildDependencies = [`^${buildName}`, ...(node.implicit.length > 0 ? [{ projects: [...node.implicit], target: buildName }] : [])];
                                const readInputs = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [
                                    ...rows,
                                    ...[...(node.root === '.' ? [] : node.bases), ...(node.test ? [node.testResults] : [])]
                                        .map((at) => posix.relative(node.root, at))
                                        .filter((at) => at !== '' && NxWorkspace.isContained(at))
                                        .map((at) => `!${posix.join('{projectRoot}', escapeGlob(at), '**')}`),
                                    { runtime: 'dotnet --version' },
                                    ...Array.dedupe(node.environment).map((name) => ({ env: name })),
                                    ...Array.dedupe(node.runtime)
                                        .filter((runtime) => runtime !== 'dotnet --version')
                                        .map((runtime) => ({ runtime })),
                                    ...Array.dedupe(files).map((input) => NxWorkspace.fileset(input)),
                                ];
                                const configure = (settings: (mode: Node['evaluated']) => object) => ({
                                    options: settings(node.evaluated),
                                    configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), settings(mode)] as const),
                                });
                                const compile = (owned: string, command: (mode: Node['evaluated']) => object): TargetConfiguration => ({
                                    executor: context.executor('build'),
                                    ...configure((mode) => ({ project: node.file, ...command(mode) })),
                                    cache: true,
                                    inputs: readInputs([...inputs, ...Array.fromNullishOr(node.releases).flatMap(({ shipped, unshipped }) => [shipped, unshipped])], owned, '^default', context.platformInput, ...replay),
                                });
                                const referenced = closure.filter(({ index }) => index !== node.index).map(Struct.get('name'));
                                const selections = node.frameworks.length > 1 ? node.frameworks.map((framework) => ['--framework', framework] as const) : [[] as const];
                                const cleanPatterns = Array.dedupe([...node.bases, ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
                                const known = new Set([...report.evaluated, ...node.locks]);
                                const listings = Array.dedupe([...closure.flatMap((each) => [...each.inputs, ...each.testInputs]).filter((at) => !known.has(at)), ...releases.flatMap(({ shipped, unshipped }) => [shipped, unshipped])].map(escapeGlob));
                                const locked = Record.fromIterableWith(node.packages, (reference) => [reference.id, formatExternalName(reference)] as const);
                                const archives = [
                                    ...(node.packable && !node.yak
                                        ? [
                                              {
                                                  marked: {},
                                                  extension: 'nupkg',
                                                  pack: compile('{projectRoot}/**/*', ({ configuration, packed }) => ({ command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(escapeGlob(packed || node.root), '*.nupkg')] })),
                                                  described: `${node.name} into a NuGet package`,
                                                  installs: [],
                                                  push: `dotnet nuget push {args.file} --skip-duplicate --api-key "$${options.nugetCredential}"`,
                                                  credential: options.nugetCredential,
                                                  published: `Publishes ${node.name} NuGet packages`,
                                              },
                                          ]
                                        : []),
                                    ...(node.yak ? [node.name] : []).map((name) => ({
                                        marked: { technology: 'yak' },
                                        extension: 'yak',
                                        pack: {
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
                                            inputs: readInputs(inputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, { runtime: 'yak version' }),
                                        },
                                        described: `${name} into a Rhino Yak archive`,
                                        installs: [
                                            {
                                                verb: 'install',
                                                technology: 'yak',
                                                target: {
                                                    executor: context.executor('yak-install'),
                                                    options: { name },
                                                    configurations: configure(() => ({})).configurations,
                                                    dependsOn: [packName],
                                                    inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                    metadata: { description: `Installs ${name} into Rhino through yak install` },
                                                },
                                            },
                                        ],
                                        push: `${options.yakCredential === 'YAK_TOKEN' ? '' : `YAK_TOKEN="$${options.yakCredential}" `}yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`,
                                        credential: options.yakCredential,
                                        published: `Publishes ${name} .yak archives to the Rhino Yak server`,
                                    })),
                                ];
                                return {
                                    projects: {
                                        [node.root]: {
                                            name: node.name,
                                            projectType: node.projectType,
                                            metadata: {
                                                technologies: ['dotnet', node.language, ...(node.yak ? ['yak'] : [])],
                                                platforms: Option.getOrUndefined(node.platforms),
                                                ...Option.match(Option.fromNullishOr(runtimeHost), { onNone: Record.empty, onSome: (entry) => ({ host: entry }) }),
                                            },
                                            ...Array.match(node.benchmarks, { onEmpty: Record.empty, onNonEmpty: () => ({ tags: [node.benchHost === null ? 'bench:headless' : 'bench:host'] }) }),
                                            ...(cleanPatterns.length > 0 && { clean: { patterns: cleanPatterns } }),
                                            ...(node.released && {
                                                release: {
                                                    version: {
                                                        versionActionsOptions: {
                                                            manifests: node.versioned ? [posix.basename(node.file)] : [],
                                                            releases,
                                                            ...(node.yak && { yak: { ...(options.yakSource !== undefined && { source: options.yakSource }) } }),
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
                                                                command: [build, '--configuration', configuration, '-p:EnforceCodeStyleInBuild=false'],
                                                                outputs: [...outputs.map(escapeGlob), ...published.map(escapeGlob), ...documents],
                                                                solution: modes.every((mode) => mode.configuration === configuration) ? {} : Record.fromIterableWith(modes, (mode) => [mode.file, `${mode.configuration}|${mode.platform}`] as const),
                                                            };
                                                        }),
                                                        dependsOn: buildDependencies,
                                                        metadata: { description: `Runs dotnet ${build} on ${node.name}` },
                                                    },
                                                },
                                                ...Record.collect(
                                                    {
                                                        check: { formats: [['style', '--verify-no-changes']], targets: node.checks, settings: { cache: true }, description: `Reports the IDE code style diagnostics of ${node.name}${node.checks.length > 0 ? ` and runs ${node.checks.join(', ')}` : ''}` },
                                                        fix: { formats: [['style'], ['analyzers']], targets: [], settings: { parallelism: false }, description: `Applies dotnet format style and analyzer fixes to ${node.name}` },
                                                    },
                                                    (verb, { formats, targets, settings, description }) => ({
                                                        verb,
                                                        merge: true,
                                                        target: {
                                                            executor: context.nxExecutor('run'),
                                                            options: {
                                                                commands: [
                                                                    ...formats.flatMap((stated) => selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', ...stated, node.file, ...selection])),
                                                                    ...targets.map((stated): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'msbuild', node.file, `-target:${stated}`]),
                                                                ],
                                                                ...UndefinedOr.map(options.formatTempDir, (directory) => ({ directories: [directory], env: { TMPDIR: directory } })),
                                                            },
                                                            ...settings,
                                                            dependsOn: [buildName],
                                                            inputs: readInputs(inputs, 'default', ...(referenced.length > 0 ? [{ input: 'default', projects: referenced }] : [])),
                                                            metadata: { description },
                                                        },
                                                    }),
                                                ),
                                                ...(node.test
                                                    ? [
                                                          {
                                                              verb: hosted ? 'test-host' : 'test',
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
                                                ...Array.match(
                                                    node.benchmarks.filter(({ configuration }) => configuration === 'Release'),
                                                    {
                                                        onEmpty: () => [],
                                                        onNonEmpty: (benchmarks) => [
                                                            {
                                                                verb: 'bench',
                                                                target: {
                                                                    executor: context.executor('bench'),
                                                                    options: {
                                                                        project: node.file,
                                                                        frameworks: Array.dedupe(benchmarks.map(Struct.get('framework'))),
                                                                        outputDir: context.resolveOutput(options.benchOutputPath ?? '.artifacts/dotnet/bench/{projectName}', node.root, node.name),
                                                                        ...NxWorkspace.benchmarkPaths(node, context),
                                                                        ecosystem: node.benchHost === 'rhino' ? 'rhino' : 'dotnet',
                                                                        ...Option.match(Option.fromNullishOr(node.benchHost), { onNone: Record.empty, onSome: (entry) => ({ benchHost: entry }) }),
                                                                    },
                                                                    configurations: {
                                                                        update: { updateBaseline: true },
                                                                        smoke: { profile: 'smoke' },
                                                                        proxy: { profile: 'proxy' },
                                                                        ...(node.benchHost === 'rhino'
                                                                            ? Record.map(
                                                                                  Array.groupBy(
                                                                                      node.benchmarks.filter(({ configuration }) => configuration === 'Headless' || configuration === 'Interface'),
                                                                                      ({ configuration }) => configuration.toLowerCase(),
                                                                                  ),
                                                                                  (runs, profile) => ({ profile, frameworks: Array.dedupe(runs.map(Struct.get('framework'))) }),
                                                                              )
                                                                            : { analysis: { profile: 'analysis' }, simd: { profile: 'simd' } }),
                                                                    },
                                                                    cache: false,
                                                                    parallelism: false,
                                                                    dependsOn: buildDependencies,
                                                                    inputs: readInputs(inputs, 'default', '^default', context.platformInput, ...replay),
                                                                    metadata: { description: `Runs BenchmarkDotNet benchmarks of ${node.name} gated by @rasm/nx/benchmark` },
                                                                },
                                                            },
                                                        ],
                                                    },
                                                ),
                                                ...archives.flatMap(({ marked, extension, pack, described, installs, push, credential, published }) => [
                                                    { verb: 'pack', ...marked, release: node.released, target: { ...pack, dependsOn: [buildName], metadata: { description: `Packs ${described}` } } },
                                                    ...installs,
                                                    ...(node.released ? [context.publish({ ...marked, dependsOn: [packName], files: [`**/[!.]*.${extension}`], options: { commands: [push], credentials: [credential] }, description: published })] : []),
                                                ]),
                                            ],
                                        },
                                    },
                                    externalNodes: Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [
                                        formatExternalName(reference),
                                        { type: 'nuget', name: formatExternalName(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } },
                                    ]),
                                    edges: [
                                        ...node.references.map((reference): RawProjectGraphDependency => ({ source: node.root, target: reference.root, ...(reference.declared === node.file && reference.linked ? { type: DependencyType.static, sourceFile: node.file } : { type: DependencyType.implicit }) })),
                                        ...[...node.implicit, ...node.testPackages].map((name): RawProjectGraphDependency => ({ source: node.root, target: names[name] ?? name, type: DependencyType.implicit })),
                                        ...node.packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source: node.root, target: formatExternalName(reference), type: DependencyType.implicit })),
                                        ...node.packages.flatMap((reference) => Array.flatMapNullishOr(reference.dependencies, (id) => locked[id]).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
                                    ],
                                    ...stamped(node.root, [node.file, ...report.evaluated, ...node.locks, ...closure.map(Struct.get('file'))]),
                                    ...(listings.length > 0 && { listings }),
                                    installed: Array.dedupe([...stamps.installed, ...node.restored.map((at) => resolve(workspaceRoot, at))]),
                                };
                            },
                        ]),
                    };
                }),
            }),
        );
        return (file: string) => results[file]?.();
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
