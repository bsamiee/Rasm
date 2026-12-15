import { posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, normalizePath, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Effect, Option, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['formatTempDir', 'benchOutputPath'], Schema.optionalKey(Schema.NonEmptyString)),
        nugetCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_]\w*$/u)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('NUGET_API_KEY'))),
    }),
) {}

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents', 'testFrameworks'], Schema.Array(Schema.String)) });

class Node extends Schema.Opaque<Node>()(
    Schema.Struct({
        ...Struct.Record(['file', 'name', 'language', 'platform', 'assetsFile', 'testResults', 'artifacts'], Schema.String),
        ...Struct.Record(['test', 'packable', 'publishable'], Schema.Boolean),
        version: Schema.NullOr(Schema.String),
        ...Struct.Record(['frameworks', 'inputs', 'testInputs', 'bases', 'locks', 'restored', 'platforms', 'implicit', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
        imports: Schema.Array(Schema.String),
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
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options, workspaceRoot } = context;
        const [{ Analyzer }, { bench }] = yield* Effect.all([Effect.promise(() => import('#/analyzer')), Effect.promise(() => import('#/executors/bench/executor'))], { concurrency: 'unbounded' });
        const evaluation = yield* Analyzer.evaluate(workspaceRoot, missed);
        const results = yield* Result.match(evaluation, {
            onFailure: (reason) => {
                const error = new Cause.UnknownError(reason, `no MSBuild project: ${reason}`);
                return (
                    missed.some((file) => PROJECTS.includes(posix.extname(file).toLowerCase()))
                        ? Config.option(Config.Boolean('NX_DOTNET_REQUIRE_PROJECT_GRAPH')).pipe(
                              Effect.flatMap(
                                  Option.match({
                                      onNone: () => Effect.logWarning(error.message),
                                      onSome: (required) => (required ? Effect.fail(error) : Effect.void),
                                  }),
                              ),
                          )
                        : Effect.void
                ).pipe(Effect.as(Record.fromIterableWith(missed, (file) => [file, () => ({ sources: [escapeGlob(file), escapeGlob(context.relativize(Analyzer.packaged))], executables: ['dotnet'], environment: ['NX_DOTNET_REQUIRE_PROJECT_GRAPH'] })])));
            },
            onSuccess: Effect.fnUntraced(function* ({ analyzer, stdout, installed, sources }) {
                const report = yield* decodeReport(stdout).pipe(Effect.catchTag('SchemaError', (error) => new Cause.UnknownError(error, `${context.relativize(analyzer)} report unreadable: ${error.message}`)));
                const probed = Array.dedupe(report.probed.map((at) => context.relativize(at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
                const tracked = new Set((yield* context.glob(Array.dedupe([...report.nodes.flatMap(({ inputs, testInputs }) => [...inputs, ...testInputs]), ...Record.values(report.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade]), ...probed]).map(escapeGlob))).flat());
                const track = (files: readonly string[]) => files.filter((at) => tracked.has(at));
                const located = report.nodes.map((node) => ({
                    ...node,
                    root: posix.dirname(node.file),
                    platforms: Option.all(node.platforms.map(NxWorkspace.platform)).pipe(
                        Option.map((list): readonly NodeJS.Platform[] => Array.dedupe(list)),
                        Option.filter(Array.isReadonlyArrayNonEmpty<NodeJS.Platform>),
                    ),
                }));
                const foreign = new Set(located.filter(({ platforms }) => Option.exists(platforms, (supported) => !supported.includes(platform))).map(Struct.get('root')));
                const nodes = located.map((node) => ({
                    ...node,
                    released: node.version !== null && node.packable,
                    inputs: track(node.inputs),
                    testInputs: track(node.testInputs),
                    references: node.references.filter(({ linked, root }) => linked || !foreign.has(root)),
                    test: node.test && !foreign.has(node.root),
                    benchmarks: node.test || foreign.has(node.root) ? [] : node.benchmarks.filter(({ platform: target }) => target === '' || Option.exists(NxWorkspace.platform(target), (known) => known === platform)),
                }));
                const roots = Record.fromIterableWith(nodes, (node) => [node.root, node] as const);
                const names = Record.fromIterableWith(nodes, (node) => [node.name, node.root] as const);
                const configByName = new Map(context.configFiles.filter((file) => PROJECTS.includes(posix.extname(file).toLowerCase())).map((file) => [posix.parse(file).name, posix.dirname(file)] as const));
                const edges = nodes.flatMap((node) => Array.flatMapNullishOr(node.references, ({ root }) => roots[root]).map((target) => [node, target] as const));
                const references = Reach(nodes, edges);
                const unreleased = Reach(
                    nodes,
                    edges.filter(([, target]) => !target.released),
                );
                const missedSet = new Set(missed);
                const absent = probed.filter((at) => !tracked.has(at));
                const stamps = {
                    installed,
                    executables: ['dotnet'],
                    environment: Array.dedupe(['DOTNET_ROOT', 'NX_DOTNET_REQUIRE_PROJECT_GRAPH', ...report.variables]),
                };
                const stamped = (atRoot: string, files: readonly string[], extraEnv: readonly string[] = []) => ({
                    ...stamps,
                    environment: Array.dedupe([...stamps.environment, ...extraEnv]),
                    sources: Array.dedupe([
                        ...NxWorkspace.ancestorsOrSelf(atRoot).map((at) => posix.join(escapeGlob(at), Analyzer.settings)),
                        ...[...files, ...absent.filter((at) => NxWorkspace.isContained(posix.relative(atRoot, at)) || NxWorkspace.ancestorsOrSelf(atRoot).includes(posix.dirname(at)))].map(escapeGlob),
                        ...sources,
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
                        const move = ['dotnet', normalizePath(relative(resolve(workspaceRoot, root), analyzer)), 'upgrade', solution] as const;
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
                                            options: {
                                                cwd: root,
                                                commands: [{ apply: move, preview: [...move, '--dry-run'], env: Analyzer.environment }, { apply: ['dotnet', 'restore', solution, '--force-evaluate', '-p:RestoreLockedMode=false'] }],
                                            },
                                            inputs: Array.dedupe([...declared, ...upgrade.map((at) => NxWorkspace.fileset(at))]),
                                            description: `Moves central package versions of ${solution} to the newest releases their ranges and consuming frameworks allow, then updates lock files`,
                                        }),
                                    ],
                                },
                            },
                            ...stamped(root, [file, ...members, ...inputs, ...upgrade]),
                        };
                    }),
                    ...Record.fromIterableWith(
                        nodes.filter(({ file }) => missedSet.has(file)),
                        (node) => [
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
                                const compile = (owned: readonly string[], command: (mode: Node['evaluated']) => object): TargetConfiguration => ({
                                    executor: context.executor('build'),
                                    ...configure((mode) => ({ project: node.file, artifacts: node.artifacts, ...command(mode) })),
                                    cache: true,
                                    inputs: readInputs([...inputs, ...Array.fromNullishOr(node.releases).flatMap(({ shipped, unshipped }) => [shipped, unshipped])], ...owned, '^default', context.platformInput),
                                });
                                const referenced = closure.filter((other) => other !== node).map(Struct.get('name'));
                                const selections = node.frameworks.length > 1 ? node.frameworks.map((framework) => ['--framework', framework] as const) : [[] as const];
                                const cleanPatterns = Array.dedupe([...node.bases, ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
                                const ownImports = Array.dedupe(closure.flatMap(Struct.get('imports')));
                                const known = new Set([...ownImports, ...node.locks]);
                                const listings = Array.dedupe([...closure.flatMap((each) => [...each.inputs, ...each.testInputs]).filter((at) => !known.has(at)), ...releases.flatMap(({ shipped, unshipped }) => [shipped, unshipped])].map(escapeGlob));
                                const locked = new Map(node.packages.map((reference) => [reference.id.toLowerCase(), formatExternalName(reference)] as const));
                                const compilation = compile(['default'], ({ configuration, outputs, published, documents }) => ({
                                    command: [build, '--configuration', configuration],
                                    outputs: [...outputs.map(escapeGlob), ...published.map(escapeGlob), ...documents],
                                    solution: Option.liftPredicate(
                                        closure.map((each) => ({ file: each.file, platform: each.platform, configuration: (each.declared.find((mode) => mode.configuration.toLowerCase() === configuration.toLowerCase()) ?? each.evaluated).configuration })),
                                        (modes) => !modes.every((mode) => mode.configuration === configuration),
                                    ).pipe(
                                        Option.map((modes) => Record.fromIterableWith(modes, (mode) => [mode.file, `${mode.configuration}|${mode.platform}`] as const)),
                                        Option.getOrElse(() => ({})),
                                    ),
                                }));
                                const formatInputs = readInputs(inputs, 'default', ...(referenced.length > 0 ? [{ input: 'default', projects: referenced }] : []));
                                const formatDirectory = UndefinedOr.map(options.formatTempDir, (directory) => ({ directories: [directory], env: { TMPDIR: directory } }));
                                const check: TargetConfiguration = {
                                    executor: context.nxExecutor('run'),
                                    cache: true,
                                    inputs: [...formatInputs, context.platformInput],
                                    ...configure(({ configuration }) => ({
                                        commands: [
                                            ...selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', 'style', '--verify-no-changes', '--no-restore', node.file, ...selection]),
                                            ...node.checks.map((target): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'msbuild', node.file, `-t:${target}`, `-p:Configuration=${configuration}`]),
                                        ],
                                        ...formatDirectory,
                                    })),
                                    metadata: { description: `Reports IDE diagnostics of ${node.name} that builds omit through dotnet format style${Array.match(node.checks, { onEmpty: () => '', onNonEmpty: (checks) => `, then runs ${checks.join(', ')}` })}` },
                                };
                                return {
                                    projects: {
                                        [node.root]: {
                                            name: node.name,
                                            projectType: node.projectType,
                                            metadata: {
                                                technologies: ['dotnet', node.language],
                                                platforms: Option.getOrUndefined(node.platforms),
                                                ...(runtimeHost !== null && { host: runtimeHost }),
                                                ...(compilerDependencies.length > 0 && { compilerDependencies }),
                                            },
                                            ...(cleanPatterns.length > 0 && { clean: { patterns: cleanPatterns } }),
                                            ...(node.released && {
                                                release: {
                                                    version: {
                                                        versionActionsOptions: {
                                                            manifests: [posix.basename(node.file)],
                                                            releases,
                                                        },
                                                    },
                                                },
                                            }),
                                            targets: [
                                                {
                                                    verb: 'build',
                                                    target: {
                                                        ...compilation,
                                                        dependsOn: buildDependencies,
                                                        metadata: { description: `Runs dotnet ${build} on ${node.name}` },
                                                    },
                                                },
                                                {
                                                    verb: 'check',
                                                    merge: true,
                                                    target: { ...check, dependsOn: [buildName] },
                                                },
                                                {
                                                    verb: 'fix',
                                                    merge: true,
                                                    target: {
                                                        executor: context.nxExecutor('run'),
                                                        options: {
                                                            commands: [['style'], ['analyzers', '--no-restore'], ['whitespace', '--no-restore']].flatMap((stated) => selections.map((selection): Array.NonEmptyReadonlyArray<string> => ['dotnet', 'format', ...stated, node.file, ...selection])),
                                                            ...formatDirectory,
                                                        },
                                                        parallelism: false,
                                                        dependsOn: buildDependencies,
                                                        inputs: formatInputs,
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
                                                        const row = Plugin.bench(context, {
                                                            dependsOn: buildDependencies,
                                                            inputs: readInputs(inputs, 'default', '^default', context.platformInput),
                                                            options: {
                                                                project: node.file,
                                                                ...configured(Array.findFirst(benchmarks, ({ configuration }) => configuration === node.evaluated.configuration).pipe(Option.getOrElse(() => Array.headNonEmpty(benchmarks)))),
                                                                outputDir: context.resolveOutput(options.benchOutputPath ?? posix.join(node.artifacts, 'bench', '{projectName}'), node.root, node.name),
                                                                ...(node.benchHost !== null && { benchHost: node.benchHost }),
                                                            },
                                                            configurations: {
                                                                paired: { paired: true },
                                                                ...Record.map(Record.remove(bench.runnable(node.benchHost ?? undefined).profiles, 'default'), (_, profile) => ({ profile })),
                                                                ...Record.fromIterableWith(benchmarks, (benchmark) => [benchmark.configuration.toLowerCase(), configured(benchmark)] as const),
                                                            },
                                                            description: `Runs BenchmarkDotNet benchmarks of ${node.name} gated by @rasm/benchmark`,
                                                        });
                                                        return [{ ...row, target: { ...row.target, cache: false } }];
                                                    },
                                                }),
                                                ...(node.packable
                                                    ? [
                                                          {
                                                              verb: 'pack',
                                                              release: node.released,
                                                              target: {
                                                                  ...compile(['default', '{projectRoot}/README.md'], ({ configuration, packed }) => ({ command: ['pack', '--no-build', '-restore', '--configuration', configuration], outputs: [posix.join(escapeGlob(packed || node.root), '*.nupkg')] })),
                                                                  dependsOn: [buildName],
                                                                  metadata: { description: `Packs ${node.name} into a NuGet package` },
                                                              },
                                                          },
                                                          ...(node.released
                                                              ? [
                                                                    context.publish({
                                                                        dependsOn: [packName],
                                                                        files: ['**/[!.]*.nupkg'],
                                                                        options: { commands: [`dotnet nuget push {args.file} --skip-duplicate --api-key "$${options.nugetCredential}"`], credentials: [options.nugetCredential] },
                                                                        description: `Publishes ${node.name} NuGet packages`,
                                                                    }),
                                                                ]
                                                              : []),
                                                      ]
                                                    : []),
                                            ],
                                        },
                                    },
                                    externalNodes: Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => [
                                        formatExternalName(reference),
                                        { type: 'nuget', name: formatExternalName(reference), data: { version: reference.version, packageName: reference.id, hash: reference.hash } },
                                    ]),
                                    edges: [
                                        ...node.references.map((reference): RawProjectGraphDependency => ({ source: node.root, target: reference.root, ...(reference.declared === node.file && reference.linked ? { type: DependencyType.static, sourceFile: node.file } : { type: DependencyType.implicit }) })),
                                        ...node.implicit.map((name): RawProjectGraphDependency => ({ source: node.root, target: names[name] ?? configByName.get(name) ?? name, type: DependencyType.implicit })),
                                        ...node.packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source: node.root, target: formatExternalName(reference), type: DependencyType.implicit })),
                                        ...node.packages.flatMap((reference) => Array.flatMapNullishOr(reference.dependencies, (id) => locked.get(id.toLowerCase())).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
                                    ],
                                    ...stamped(node.root, [node.file, ...ownImports, ...node.locks, ...closure.map(Struct.get('file'))], node.environment),
                                    ...(listings.length > 0 && { listings }),
                                    installed: Array.dedupe([...stamps.installed, ...node.restored.map((at) => resolve(workspaceRoot, at))]),
                                };
                            },
                        ],
                    ),
                };
            }),
        });
        return (file: string) => results[file]?.();
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
