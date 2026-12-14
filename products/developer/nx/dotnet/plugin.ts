import { dirname, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, normalizePath, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { isCI, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Duration, Effect, FileSystem, Match, Option, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const PLATFORMS: Record.ReadonlyRecord<string, NodeJS.Platform> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };
const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const ENVIRONMENT = { DOTNET_EnableDiagnostics_IPC: '0' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['formatTempDir', 'yakOutputPath', 'yakSource', 'benchOutputPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Record.map({ yakCredential: 'YAK_TOKEN', nugetCredential: 'NUGET_API_KEY' }, (fallback) => Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_]\w*$/u)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
    }),
) {}

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents', 'testFrameworks'], Schema.Array(Schema.String)) });

class Node extends Schema.Opaque<Node>()(
    Schema.Struct({
        ...Struct.Record(['file', 'name', 'language', 'platform', 'assetsFile', 'testResults', 'targetExt', 'artifacts'], Schema.String),
        ...Struct.Record(['test', 'packable', 'publishable', 'versioned'], Schema.Boolean),
        enforceCodeStyle: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        ...Struct.Record(['frameworks', 'inputs', 'testInputs', 'bases', 'locks', 'restored', 'platforms', 'implicit', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
        imports: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        projectType: Schema.Literals(['application', 'library']),
        testHost: Schema.NullOr(Schema.String),
        benchHost: Schema.NullOr(Schema.String),
        benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), arguments: Schema.Array(Schema.String) })),
        evaluated: Mode,
        declared: Schema.Array(Mode),
        references: Schema.Array(Schema.Struct({ root: Schema.String, declared: Schema.String, linked: Schema.Boolean, namedOutput: Schema.Boolean })),
        packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
        releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
    }),
) {}

const decodeReport = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            nodes: Schema.Array(Node),
            solutions: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['members', 'inputs', 'upgrade'], Schema.Array(Schema.String)))),
            failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
            ...Struct.Record(['evaluated', 'probed', 'variables'], Schema.Array(Schema.String)),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatExternalName = ({ id, version }: Node['packages'][number]) => `nuget:${id}@${version}`;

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
        const [fs, { default: which }, { run }, { CommandLine }, { Analyzer }, { bench }] = yield* Effect.all(
            [FileSystem.FileSystem, Effect.promise(() => import('which')), Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('effect/process')), Effect.promise(() => import('#/analyzer')), Effect.promise(() => import('#/executors/bench/executor'))],
            { concurrency: 'unbounded' },
        );
        const [dotnet, packaged, editable] = yield* Effect.all(
            [
                Effect.tryPromise({
                    try: () => which('dotnet', { nothrow: true }),
                    catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate dotnet on PATH'),
                }),
                fs.exists(Analyzer.packaged),
                fs.exists(Analyzer.project),
            ],
            { concurrency: 'unbounded' },
        );
        const results = yield* Result.fromNullishOr(dotnet, () => 'dotnet absent').pipe(
            Result.filterOrFail(
                () => editable || packaged,
                () => `${context.relativize(Analyzer.packaged)} absent`,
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
                    ).pipe(Effect.as(Record.fromIterableWith(context.configFiles, (file) => [file, () => ({ sources: [escapeGlob(file), escapeGlob(context.relativize(Analyzer.packaged))], executables: ['dotnet'], environment: ['NX_DOTNET_REQUIRE_PROJECT_GRAPH'] })])));
                },
                onSuccess: Effect.fnUntraced(function* (host) {
                    const folder = context.relativize(dirname(Analyzer.project));
                    const contained = editable && NxWorkspace.isContained(folder);
                    const [analyzer, outside, real] = yield* Effect.all([Analyzer(workspaceRoot), editable && !contained ? fs.glob(Analyzer.sources, { root: dirname(Analyzer.project) }) : Effect.succeed(Array.empty<string>()), Effect.orElseSucceed(fs.realPath(host), () => host)], { concurrency: 'unbounded' });
                    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
                    const argv = ['dotnet', analyzer, workspaceRoot] as const;
                    const { stdout } = yield* run(argv, {
                        cwd: workspaceRoot,
                        env: ENVIRONMENT,
                        stdin: Stream.encodeText(Stream.make(context.configFiles.join('\n'))),
                        within: limit,
                    }).pipe(Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${CommandLine.display(argv)} ran past ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds`)));
                    const report = yield* decodeReport(stdout).pipe(Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${context.relativize(analyzer)} report unreadable: ${error.message}`)));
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
                    const nodes = located.map((node) => ({
                        ...node,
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
                    const edges = nodes.flatMap((node) => Array.flatMapNullishOr(node.references, ({ root }) => roots[root]).map((target) => [node, target] as const));
                    const references = Reach(nodes, edges);
                    const unreleased = Reach(
                        nodes,
                        edges.filter(([, target]) => !target.released),
                    );
                    const dist = context.relativize(dirname(Analyzer.packaged));
                    const replay = [...(contained ? [NxWorkspace.fileset(folder, Analyzer.sources)] : []), ...(!editable && NxWorkspace.isContained(dist) ? [{ fileset: NxWorkspace.fileset(dist, '*.{dll,json}'), includeIgnored: true }] : [])];
                    const absent = probed.filter((at) => !tracked.has(at));
                    const stamps = {
                        installed: [
                            real,
                            ...(editable ? [] : [analyzer]),
                            ...outside
                                .map(normalizePath)
                                .filter((file) => !file.startsWith('obj/') && !file.startsWith('bin/'))
                                .map((file) => resolve(dirname(Analyzer.project), file)),
                        ],
                        executables: ['dotnet'],
                        environment: Array.dedupe(['DOTNET_ROOT', 'NX_DOTNET_REQUIRE_PROJECT_GRAPH', ...report.variables]),
                    };
                    const stamped = (atRoot: string, files: readonly string[]) => ({
                        ...stamps,
                        sources: Array.dedupe([
                            ...NxWorkspace.ancestorsOrSelf(atRoot).map((at) => posix.join(escapeGlob(at), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}')),
                            ...[...files, ...absent.filter((at) => NxWorkspace.isContained(posix.relative(atRoot, at)) || NxWorkspace.ancestorsOrSelf(atRoot).includes(posix.dirname(at)))].map(escapeGlob),
                            ...(contained ? [posix.join(escapeGlob(folder), Analyzer.sources)] : []),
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
                            const move = ['dotnet', normalizePath(relative(join(workspaceRoot, root), analyzer)), 'upgrade', solution] as const;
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
                                                    options: { command: ['dotnet', 'restore', solution], cwd: root },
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
                                const closure = references.reach([node]);
                                const releases = Array.flatMapNullishOr(unreleased.reach([node]), Struct.get('releases'));
                                const inputs = Array.dedupe(closure.flatMap(Struct.get('inputs')));
                                const build = node.publishable ? 'publish' : 'build';
                                const hosted = node.testHost !== null;
                                const runtimeHost = node.testHost ?? node.benchHost;
                                const compilerDependencies = Record.keys(Record.filter(Array.groupBy(node.references, Struct.get('root')), (uses) => uses.every((reference) => !reference.linked && reference.namedOutput)));
                                const buildName = context.targetName('build');
                                const packName = context.targetName('pack');
                                const buildDependencies = [`^${buildName}`];
                                const readInputs = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [
                                    ...rows,
                                    ...[...(node.root === '.' ? [] : node.bases), ...(node.test ? [node.testResults] : [])]
                                        .values()
                                        .map((at) => posix.relative(node.root, at))
                                        .filter((at) => at !== '' && NxWorkspace.isContained(at))
                                        .map((at) => `!${posix.join('{projectRoot}', escapeGlob(at), '**')}`),
                                    { runtime: 'dotnet --version' },
                                    ...Array.dedupe(node.environment).map((name) => ({ env: name })),
                                    ...Array.dedupe(node.runtime)
                                        .values()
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
                                    ...configure((mode) => ({ project: node.file, artifacts: node.artifacts, ...command(mode) })),
                                    cache: true,
                                    inputs: readInputs([...inputs, ...Array.fromNullishOr(node.releases).flatMap(({ shipped, unshipped }) => [shipped, unshipped])], owned, '^default', context.platformInput, ...replay),
                                });
                                const referenced = closure.filter((other) => other !== node).map(Struct.get('name'));
                                const selections = node.frameworks.length > 1 ? node.frameworks.map((framework) => ['--framework', framework] as const) : [[] as const];
                                const cleanPatterns = Array.dedupe([...node.bases, ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
                                const ownImports = Array.dedupe(closure.flatMap((each) => (each.imports.length > 0 ? each.imports : each.inputs)));
                                const known = new Set([...ownImports, ...node.locks]);
                                const listings = Array.dedupe([...closure.flatMap((each) => [...each.inputs, ...each.testInputs]).filter((at) => !known.has(at)), ...releases.flatMap(({ shipped, unshipped }) => [shipped, unshipped])].map(escapeGlob));
                                const locked = new Map(node.packages.map((reference) => [reference.id.toLowerCase(), formatExternalName(reference)] as const));
                                const archive = Match.value(node).pipe(
                                    Match.when({ yak: true }, () => ({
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
                                        described: `${node.name} into a Rhino Yak archive`,
                                        installs: [
                                            {
                                                verb: 'install',
                                                technology: 'yak',
                                                target: {
                                                    executor: context.executor('yak-install'),
                                                    options: { name: node.name },
                                                    configurations: configure(() => ({})).configurations,
                                                    dependsOn: [packName],
                                                    inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                    metadata: { description: `Installs ${node.name} into Rhino through yak install` },
                                                },
                                            },
                                        ],
                                        push: `${options.yakCredential === 'YAK_TOKEN' ? '' : `YAK_TOKEN="$${options.yakCredential}" `}yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`,
                                        credential: options.yakCredential,
                                        published: `Publishes ${node.name} .yak archives to the Rhino Yak server`,
                                    })),
                                    Match.when({ packable: true }, () => ({
                                        marked: {},
                                        extension: 'nupkg',
                                        pack: compile('{projectRoot}/**/*', ({ configuration, packed }) => ({ command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(escapeGlob(packed || node.root), '*.nupkg')] })),
                                        described: `${node.name} into a NuGet package`,
                                        installs: [],
                                        push: `dotnet nuget push {args.file} --skip-duplicate --api-key "$${options.nugetCredential}"`,
                                        credential: options.nugetCredential,
                                        published: `Publishes ${node.name} NuGet packages`,
                                    })),
                                    Match.orElse(() => undefined),
                                );
                                const checkTargets = Match.value({ enforceCodeStyle: node.enforceCodeStyle, hasChecks: node.checks.length > 0 }).pipe(
                                    Match.when({ enforceCodeStyle: true, hasChecks: false }, () => []),
                                    Match.when({ enforceCodeStyle: true, hasChecks: true }, () => [
                                        {
                                            verb: 'check',
                                            merge: true,
                                            target: {
                                                ...compile('default', ({ configuration }) => {
                                                    const modes = closure.map((each) => ({ file: each.file, platform: each.platform, configuration: (each.declared.find((mode) => mode.configuration.toLowerCase() === configuration.toLowerCase()) ?? each.evaluated).configuration }));
                                                    return {
                                                        command: ['build', '--configuration', configuration, '--no-dependencies', `-p:BatchTargets=${node.checks.join('%3B')}`],
                                                        solution: modes.every((mode) => mode.configuration === configuration) ? {} : Record.fromIterableWith(modes, (mode) => [mode.file, `${mode.configuration}|${mode.platform}`] as const),
                                                    };
                                                }),
                                                dependsOn: [buildName],
                                                inputs: readInputs(inputs, 'default', ...(referenced.length > 0 ? [{ input: 'default', projects: referenced }] : []), context.platformInput, ...replay),
                                                metadata: { description: `Runs ${node.checks.join(', ')} on ${node.name}` },
                                            },
                                        },
                                    ]),
                                    Match.orElse(() => [
                                        {
                                            verb: 'check',
                                            merge: true,
                                            target: {
                                                executor: context.nxExecutor('run'),
                                                cache: true,
                                                options: {
                                                    commands: [
                                                        ...selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', 'style', '--verify-no-changes', node.file, ...selection]),
                                                        ...node.checks.map((target): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'msbuild', node.file, `-t:${target}`]),
                                                    ],
                                                    ...UndefinedOr.map(options.formatTempDir, (directory) => ({ directories: [directory], env: { TMPDIR: directory } })),
                                                },
                                                dependsOn: [buildName],
                                                inputs: readInputs(inputs, 'default', ...(referenced.length > 0 ? [{ input: 'default', projects: referenced }] : []), context.platformInput, ...replay),
                                                metadata: { description: `Reports the IDE code style diagnostics of ${node.name} via dotnet format style${node.checks.length > 0 ? ` and runs ${node.checks.join(', ')}` : ''}` },
                                            },
                                        },
                                    ]),
                                );
                                return {
                                    projects: {
                                        [node.root]: {
                                            name: node.name,
                                            projectType: node.projectType,
                                            metadata: {
                                                technologies: ['dotnet', node.language, ...(node.yak ? ['yak'] : [])],
                                                platforms: Option.getOrUndefined(node.platforms),
                                                ...(runtimeHost !== null && { host: runtimeHost }),
                                                ...(compilerDependencies.length > 0 && { compilerDependencies }),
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
                                                                command: [build, '--configuration', configuration],
                                                                outputs: [...outputs.map(escapeGlob), ...published.map(escapeGlob), ...documents],
                                                                solution: modes.every((mode) => mode.configuration === configuration) ? {} : Record.fromIterableWith(modes, (mode) => [mode.file, `${mode.configuration}|${mode.platform}`] as const),
                                                            };
                                                        }),
                                                        dependsOn: buildDependencies,
                                                        metadata: { description: `Runs dotnet ${build} on ${node.name}` },
                                                    },
                                                },
                                                ...checkTargets,
                                                {
                                                    verb: 'fix',
                                                    merge: true,
                                                    target: {
                                                        executor: context.nxExecutor('run'),
                                                        options: {
                                                            commands: [['style'], ['analyzers'], ['whitespace', '--no-restore']].flatMap((stated) => selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', ...stated, node.file, ...selection])),
                                                            ...UndefinedOr.map(options.formatTempDir, (directory) => ({ directories: [directory], env: { TMPDIR: directory } })),
                                                        },
                                                        parallelism: false,
                                                        dependsOn: [buildName],
                                                        inputs: readInputs(inputs, 'default', ...(referenced.length > 0 ? [{ input: 'default', projects: referenced }] : [])),
                                                        metadata: { description: `Applies style and analyzer fixes to ${node.name}, then formats whitespace` },
                                                    },
                                                },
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
                                                ...Array.match(node.benchmarks, {
                                                    onEmpty: () => [],
                                                    onNonEmpty: (benchmarks) => {
                                                        const configured = ({ configuration, arguments: words, suite }: Node['benchmarks'][number]) => ({
                                                            configuration,
                                                            frameworks: Array.dedupe(benchmarks.filter((each) => each.configuration === configuration).map(Struct.get('framework'))),
                                                            arguments: words,
                                                            suite: [node.name, suite].filter(String.isNonEmpty).join('.'),
                                                        });
                                                        return [
                                                            {
                                                                verb: 'bench',
                                                                target: {
                                                                    executor: context.executor('bench'),
                                                                    options: {
                                                                        project: node.file,
                                                                        ...configured(Array.findFirst(benchmarks, ({ configuration }) => configuration === node.evaluated.configuration).pipe(Option.getOrElse(() => Array.headNonEmpty(benchmarks)))),
                                                                        outputDir: context.resolveOutput(options.benchOutputPath ?? posix.join(node.artifacts, 'bench', '{projectName}'), node.root, node.name),
                                                                        ...NxWorkspace.benchmarkPaths(node, context),
                                                                        ...(node.benchHost !== null && { benchHost: node.benchHost }),
                                                                    },
                                                                    configurations: {
                                                                        update: { updateBaseline: true },
                                                                        paired: { paired: true },
                                                                        ...Record.map(Record.remove(bench.runnable(node.benchHost ?? undefined).profiles, 'default'), (_, profile) => ({ profile })),
                                                                        ...Record.fromIterableWith(benchmarks, (benchmark) => [benchmark.configuration.toLowerCase(), configured(benchmark)] as const),
                                                                    },
                                                                    cache: false,
                                                                    parallelism: false,
                                                                    dependsOn: buildDependencies,
                                                                    inputs: readInputs(inputs, 'default', '^default', context.platformInput, ...replay),
                                                                    metadata: { description: `Runs BenchmarkDotNet benchmarks of ${node.name} gated by @rasm/nx/benchmark` },
                                                                },
                                                            },
                                                        ];
                                                    },
                                                }),
                                                ...Array.fromNullishOr(archive).flatMap(({ marked, extension, pack, described, installs, push, credential, published }) => [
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
                                        ...node.packages.flatMap((reference) => Array.flatMapNullishOr(reference.dependencies, (id) => locked.get(id.toLowerCase())).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
                                    ],
                                    ...stamped(node.root, [node.file, ...ownImports, ...node.locks, ...closure.map(Struct.get('file'))]),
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
