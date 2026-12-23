import { posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Effect, Option, Order, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const WORKLOADS = { variable: 'DOTNET_CLI_HOME', links: ['.dotnet/{*packs,sdk-manifests}'], copies: ['.dotnet/metadata/workloads/*/*/InstallState/default.json'] } as const;
const TEST_ENVIRONMENT = ['FONTCONFIG_FILE', 'TESTINGPLATFORM_EXITCODE_IGNORE', 'TESTINGPLATFORM_EXIT_PROCESS_ON_UNHANDLED_EXCEPTION', 'TESTINGPLATFORM_DEADLINE', 'TESTINGPLATFORM_DEADLINE_STOP_MARGIN', 'TESTINGPLATFORM_DEADLINE_DUMP_MARGIN'];
const SAMPLE_ENVIRONMENT = ['CsCheck_Iter', 'CsCheck_Time', 'CsCheck_Replay', 'CsCheck_Threads', 'CsCheck_Seed', 'CsCheck_Sigma', 'CsCheck_Timeout', 'CsCheck_Ulps', 'CsCheck_WhereLimit', 'CsCheck_SingleLimit', 'CsCheck_AllocAll', 'CsCheck_WarmUp'];

const projectGraphEnvironment = { NX_DOTNET_REQUIRE_PROJECT_GRAPH: Config.Boolean };
const projectGraphRequired = Config.all(Record.map(projectGraphEnvironment, (read, key) => Config.option(read(key)))).pipe(Config.map(({ NX_DOTNET_REQUIRE_PROJECT_GRAPH }) => NX_DOTNET_REQUIRE_PROJECT_GRAPH));

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ ...Struct.Record(['benchOutputPath', 'workloads'], Schema.optionalKey(Schema.NonEmptyString)), nugetCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Z_a-z]\w*$/v)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('NUGET_API_KEY'))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const literal = (path: string) => escapeGlob(path).replaceAll(',', '[,]');
const isProject = (file: string) => PROJECTS.includes(posix.extname(file).toLowerCase());
const formatExternalName = ({ id, version }: { readonly id: string; readonly version: string }) => `nuget:${id}@${version}`;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/*{${[...PROJECTS, '.slnx', '.sln'].join(',')}}`,
    options: Options,
    technology: 'dotnet',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options, workspaceRoot } = context;
        const [{ MSBuild }, { MsbuildAnalyzer }] = yield* Effect.promise(() => Promise.all([import('@rasm/nx/msbuild'), import('@rasm/nx/msbuild-analyzer')]));
        const solutions = context.configFiles.filter((file) => !isProject(file));
        const analysis = yield* MSBuild.evaluate(context, Array.dedupe(Array.appendAll(missed, solutions)));
        const track = Result.merge(analysis).stamp;
        const environment = Struct.keys(projectGraphEnvironment);
        const stamp = (root: string, paths: Parameters<typeof track>[1]) => track(root, { ...paths, environment });
        return yield* Result.match(analysis, {
            onFailure: Effect.fnUntraced(function* ({ error }) {
                const required = yield* projectGraphRequired;
                yield* missed.some(isProject) ? Option.match(required, { onNone: () => Effect.logWarning(error.message), onSome: (refuses) => (refuses ? error : Effect.void) }) : Effect.void;
                return (file: string) => stamp(posix.dirname(file), { files: [file] });
            }),
            onSuccess: Effect.fnUntraced(function* ({ report, upgrade: upgradeSolution }) {
                const buildWeight = Option.getOrElse(yield* MsbuildAnalyzer.maxCpuCount, () => context.cores);
                const nodes = report.nodes.map((node) => {
                    const host = node.platforms.length === 0 || node.platforms.some((supported) => supported === platform);
                    return {
                        ...node,
                        root: posix.dirname(node.file),
                        released: node.version !== null && node.packable,
                        test: node.test && host,
                        benchmarks: node.test || !host ? [] : node.benchmarks.filter(({ platform: target }) => target === '' || NxWorkspace.platform(target).pipe(Option.getOrUndefined) === platform),
                    };
                });
                const benchProfiles: (host?: string) => readonly string[] = yield* nodes.some(({ benchmarks }) => benchmarks.length > 0)
                    ? Effect.promise(() => import('#/executors/bench/executor')).pipe(
                          Effect.map(
                              ({ bench }) =>
                                  (host?: string): readonly string[] =>
                                      bench.runnable(host).profiles,
                          ),
                      )
                    : Effect.succeed(() => Array.empty<string>());
                const roots = Record.fromIterableWith(nodes, (node) => [node.root, node] as const);
                const names = Record.fromIterableWith(nodes, (node) => [node.name, node.root] as const);
                const configByName = new Map(context.configFiles.filter(isProject).map((file) => [posix.parse(file).name, posix.dirname(file)] as const));
                const linkings = nodes.flatMap((node) => node.references.flatMap((reference) => Array.fromNullishOr(roots[reference.root]).map((target) => ({ ...reference, node, target }))));
                const linkingsOf = Map.groupBy(linkings, Struct.get('node'));
                const edges = linkings.map(({ node, target }) => [node, target] as const);
                const references = Reach(nodes, edges);
                const compiled = Reach(
                    nodes,
                    linkings.filter(Struct.get('linked')).map(({ node, target }) => [node, target] as const),
                );
                const unreleased = Reach(
                    nodes,
                    edges.filter(([, target]) => !target.released),
                );
                const missedSet = new Set(missed);
                const owners = new Map(Array.sortWith(Record.toEntries(report.solutions), ([file]) => file, Order.flip(Order.String)).flatMap(([file, { members }]) => members.map((member) => [member, file] as const)));
                const solutionRoots = new Set(solutions.map((file) => posix.dirname(file)));
                const workloadOwner = UndefinedOr.map(options.workloads, (at) => NxWorkspace.ancestorsOrSelf(posix.dirname(at)).find((folder) => solutionRoots.has(folder)));
                const buildName = context.targetName('build');
                const packName = context.targetName('pack');
                const restoreName = context.targetName('restore');
                const buildDependencies = [`^${buildName}`];
                const restore = (subject: string, cwd: string, modes: readonly string[], inputs: NonNullable<TargetConfiguration['inputs']>) => {
                    const command = ['dotnet', 'restore', subject, ...(isProject(subject) ? ['--no-dependencies'] : [])];
                    return {
                        verb: 'restore',
                        target: {
                            executor: context.nxExecutor('run'),
                            weight: context.cores,
                            options: { commands: [command], cwd, env: MsbuildAnalyzer.environment },
                            configurations: Record.fromIterableWith(modes, (configuration) => [configuration.toLowerCase(), { commands: [[...command, `-p:Configuration=${configuration}`]] }] as const),
                            cache: false,
                            parallelism: false,
                            inputs,
                            metadata: { description: `Restores NuGet packages for ${posix.basename(subject)}, writing its lock files outside CI` },
                        },
                    };
                };
                const results = {
                    ...Record.fromIterableWith(report.failures, ({ file, message }) => [file, () => new Cause.UnknownError(file, message)] as const),
                    ...Record.map(report.solutions, ({ members: stated, inputs, upgrade, configurations }, file) => () => {
                        const members = stated.filter(NxWorkspace.isContained);
                        const root = posix.dirname(file);
                        const solution = posix.basename(file);
                        const declared = Array.dedupe([file, ...inputs, ...members]).map((at) => NxWorkspace.fileset(at));
                        const rolled = options.workloads !== undefined && workloadOwner === root ? options.workloads : undefined;
                        return {
                            projects: {
                                [root]: {
                                    name: context.readProjectName(root, posix.parse(file).name),
                                    targets: [
                                        restore(solution, root, configurations, [...declared, { runtime: 'dotnet --version' }]),
                                        context.upgrade({
                                            weight: context.cores,
                                            options: { cwd: root, commands: [upgradeSolution(root, solution, rolled), { apply: ['dotnet', 'restore', solution, '--force-evaluate'] }] },
                                            inputs: Array.dedupe([...declared, ...[...upgrade, ...Array.fromNullishOr(rolled)].map((at) => NxWorkspace.fileset(at))]),
                                            description: `Moves central package versions of ${solution} to the newest releases their ranges and consuming frameworks allow${rolled === undefined ? '' : ` and the workload manifests ${rolled} pins to the newest releases of their feature bands`}, then restores the moved versions and updates lock files`,
                                        }),
                                    ],
                                },
                            },
                            ...stamp(root, { files: [file, ...members, ...inputs, ...upgrade] }),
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
                                const produced = (paths: readonly string[]) =>
                                    Array.match(Array.dedupe(paths), { onEmpty: Array.empty<{ dependentTasksOutputFiles: string; transitive: boolean }>, onNonEmpty: (globs) => [{ dependentTasksOutputFiles: globs.length === 1 ? globs[0] : `{${globs.join(',')}}`, transitive: true }] });
                                const nativeInputs = produced(closure.flatMap(Struct.get('nativeAssets')).map(literal));
                                const linked = linkingsOf.get(node) ?? [];
                                const compiles = compiled.reach([node], 'outgoing', true);
                                const compileInputs = [
                                    ...(node.implicit.some(Struct.get('linked')) ? ['^default'] : []),
                                    ...produced([
                                        ...compiles.flatMap(Struct.get('assemblies')).map(literal),
                                        ...linked
                                            .filter((reference) => !reference.linked)
                                            .flatMap(({ target }) => [target.evaluated, ...target.declared])
                                            .flatMap(({ outputs, published }) => [...outputs, ...published])
                                            .flatMap((at) => [literal(at), `${literal(at)}/**`]),
                                    ]),
                                ];
                                const compileFiles = [...node.inputs, ...compiles.flatMap(Struct.get('supplied'))];
                                const assembles = node.implicit.some(Struct.get('copied')) || linked.some((reference) => reference.linked && reference.copied);
                                const build = node.publishable ? (['-t:Publish', '-p:_IsPublishing=true'] as const) : (['-t:Build'] as const);
                                const hosted = node.testHost !== null;
                                const runtimeHost = node.testHost ?? node.benchHost;
                                const compilerDependencies = Record.keys(Record.filter(Array.groupBy(node.references, Struct.get('root')), (held) => held.every((reference) => !reference.linked && reference.namedOutput)));
                                const baseInputs: NonNullable<TargetConfiguration['inputs']> = [
                                    ...[...(node.root === '.' ? [] : node.bases), ...(node.test ? [node.testResults] : [])]
                                        .values()
                                        .map((at) => posix.relative(node.root, at))
                                        .filter((at) => at !== '' && NxWorkspace.isContained(at))
                                        .map((at) => `!${posix.join('{projectRoot}', escapeGlob(at), '**')}`),
                                    { runtime: 'dotnet --version' },
                                    ...Array.dedupe(closure.flatMap(Struct.get('environment')))
                                        .filter((name) => !NxWorkspace.isMachineVariable(name) && !Option.exists(context.env(name), NxWorkspace.isStorePath))
                                        .map((name) => ({ env: name })),
                                    ...Array.dedupe(node.runtime)
                                        .values()
                                        .filter((runtime) => runtime !== 'dotnet --version')
                                        .map((runtime) => ({ runtime })),
                                ];
                                const readInputs = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [...rows, ...baseInputs, ...Array.dedupe(files).map((input) => NxWorkspace.fileset(input))];
                                const configure = (settings: (mode: (typeof node)['evaluated']) => object) => ({ options: settings(node.evaluated), configurations: Record.fromIterableWith(node.declared, (mode) => [mode.configuration.toLowerCase(), settings(mode)] as const) });
                                const compile = (hashed: NonNullable<TargetConfiguration['inputs']>, command: (mode: (typeof node)['evaluated']) => object): TargetConfiguration => ({
                                    executor: context.executor('build'),
                                    weight: buildWeight,
                                    ...configure((mode) => ({ project: node.file, buildProjectReferences: false, ...command(mode) })),
                                    cache: true,
                                    inputs: hashed,
                                });
                                const restorer = Option.map(Option.fromUndefinedOr(owners.get(node.file)), (solution) => context.readProjectName(posix.dirname(solution), posix.parse(solution).name));
                                const prerequisites = [...buildDependencies, Option.match(restorer, { onNone: () => restoreName, onSome: (owner) => ({ projects: [owner], target: restoreName }) })];
                                const supportsFormatting = posix.extname(node.file).toLowerCase() !== '.fsproj';
                                const format = (...command: readonly [string, ...string[]]) => ({
                                    project: node.file,
                                    sources: [`${node.root}/`, ...node.inputs.filter((at) => ['.cs', '.vb'].includes(posix.extname(at).toLowerCase()))],
                                    nested: closure.filter(({ root }) => root !== node.root && NxWorkspace.isContained(posix.relative(node.root, root))).map(({ root }) => `${root}/`),
                                    command,
                                });
                                const cleanPatterns = Array.dedupe([...(String.isNonEmpty(node.artifactsName) ? [posix.join(escapeGlob(node.artifacts), '*', escapeGlob(node.artifactsName))] : node.bases), ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
                                const ownImports = Array.dedupe(closure.flatMap(Struct.get('imports')));
                                const known = new Set([...ownImports, ...node.locks]);
                                const listings = Array.dedupe([...[...inputs, ...closure.flatMap(Struct.get('testInputs'))].filter((at) => !known.has(at)), ...releases.flatMap(({ shipped, unshipped }) => [shipped, unshipped])].map(escapeGlob));
                                const locked = new Map(node.packages.map((reference) => [reference.id.toLowerCase(), formatExternalName(reference)] as const));
                                const releaseNotes = Array.fromNullishOr(node.releases).flatMap(({ shipped, unshipped }) => [shipped, unshipped]);
                                const formatInputs = readInputs(compileFiles, 'default', ...compileInputs);
                                const assembleInputs = (...owned: readonly string[]) => readInputs([...inputs, ...releaseNotes], ...owned, '^default', context.platformInput, ...nativeInputs);
                                return {
                                    projects: {
                                        [node.root]: {
                                            name: node.name,
                                            projectType: node.projectType,
                                            metadata: {
                                                technologies: ['dotnet', node.language],
                                                ...(node.platforms.length > 0 && { platforms: node.platforms }),
                                                ...(runtimeHost !== null && { host: runtimeHost }),
                                                ...(compilerDependencies.length > 0 && { compilerDependencies }),
                                                ...(node.packages.some(({ id }) => id === 'Testcontainers') && { channels: ['containers'] }),
                                            },
                                            ...(cleanPatterns.length > 0 && { clean: { patterns: cleanPatterns } }),
                                            ...(node.released && { release: { version: { versionActionsOptions: { manifests: [posix.basename(node.file)], releases } } } }),
                                            targets: [
                                                ...Option.match(restorer, { onNone: () => [restore(node.file, '.', node.declared.map(Struct.get('configuration')), [NxWorkspace.fileset(node.file), { runtime: 'dotnet --version' }])], onSome: () => [] }),
                                                {
                                                    verb: 'build',
                                                    target: {
                                                        ...compile(assembles ? assembleInputs('default') : readInputs([...compileFiles, ...releaseNotes], 'default', context.platformInput, ...compileInputs), ({ configuration, outputs, published, documents }) => {
                                                            const modes = closure.map((each) => ({ file: each.file, platform: each.platform, configuration: (each.declared.find((mode) => mode.configuration.toLowerCase() === configuration.toLowerCase()) ?? each.evaluated).configuration }));
                                                            return {
                                                                command: ['msbuild', ...build, `-p:Configuration=${configuration}`],
                                                                outputs: [...outputs.map(escapeGlob), ...published.map(escapeGlob), ...documents],
                                                                solution: modes.every((mode) => mode.configuration === configuration) ? {} : Record.fromIterableWith(modes, (mode) => [mode.file, `${mode.configuration}|${mode.platform}`] as const),
                                                            };
                                                        }),
                                                        dependsOn: prerequisites,
                                                        metadata: { description: `${node.publishable ? 'Publishes' : 'Builds'} ${node.name} with MSBuild` },
                                                    },
                                                },
                                                ...(supportsFormatting
                                                    ? [
                                                          {
                                                              verb: 'check',
                                                              merge: true,
                                                              target: {
                                                                  executor: context.executor('format'),
                                                                  cache: true,
                                                                  dependsOn: [buildName],
                                                                  inputs: [...formatInputs, context.platformInput],
                                                                  ...configure(({ configuration }) => ({ ...format('format', 'style', '--verify-no-changes'), ...(configuration !== node.evaluated.configuration && { env: { Configuration: configuration } }) })),
                                                                  metadata: { description: `Reports ${node.name} build diagnostics and checks IDE style` },
                                                              },
                                                          },
                                                          {
                                                              verb: 'fix',
                                                              target: {
                                                                  executor: context.executor('format'),
                                                                  options: format('format'),
                                                                  parallelism: false,
                                                                  dependsOn: prerequisites,
                                                                  inputs: formatInputs,
                                                                  metadata: { description: `Applies formatting, style, and analyzer fixes to ${node.name}` },
                                                              },
                                                          },
                                                      ]
                                                    : []),
                                                ...(node.checks.length > 0 || !supportsFormatting
                                                    ? [
                                                          {
                                                              verb: 'check',
                                                              technology: 'msbuild',
                                                              merge: true,
                                                              target: {
                                                                  executor: context.nxExecutor('run'),
                                                                  cache: true,
                                                                  dependsOn: [buildName],
                                                                  inputs: [...formatInputs, '^default', context.platformInput],
                                                                  ...configure(({ configuration }) => ({ commands: node.checks.map((target) => ({ command: ['dotnet', 'msbuild', node.file, `-t:${target}`, `-p:Configuration=${configuration}`] as const, env: MsbuildAnalyzer.environment })) })),
                                                                  metadata: { description: `Reports ${node.name} build diagnostics${node.checks.length > 0 ? ` and runs ${node.checks.join(', ')}` : ''}` },
                                                              },
                                                          },
                                                      ]
                                                    : []),
                                                ...(node.test
                                                    ? [
                                                          {
                                                              verb: hosted ? 'test-host' : 'test',
                                                              sampling: { flags: ['--seed'] },
                                                              toolchain: WORKLOADS,
                                                              target: {
                                                                  executor: context.executor('test'),
                                                                  weight: context.cores,
                                                                  ...configure(({ configuration }) => ({ project: node.file, configuration, resultsDirectory: posix.join(node.testResults, configuration) })),
                                                                  dependsOn: [buildName, ...(node.testPackages.length > 0 ? [{ projects: [...node.testPackages], target: packName }] : [])],
                                                                  cache: !hosted,
                                                                  parallelism: !hosted,
                                                                  inputs: readInputs(node.testInputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, ...[...TEST_ENVIRONMENT, ...(locked.has('cscheck') ? SAMPLE_ENVIRONMENT : [])].map((env) => ({ env }))),
                                                                  outputs: ['{options.resultsDirectory}'],
                                                                  metadata: { description: `Runs ${hosted ? `${node.testHost} host ` : ''}tests of ${node.name}` },
                                                              },
                                                          },
                                                      ]
                                                    : []),
                                                ...Array.match(node.benchmarks, {
                                                    onEmpty: () => [],
                                                    onNonEmpty: (benchmarks) => {
                                                        const configured = ({ configuration, arguments: words, suite }: (typeof benchmarks)[number]) => ({
                                                            configuration,
                                                            frameworks: Array.dedupe(benchmarks.filter((each) => each.configuration === configuration).map(Struct.get('framework'))),
                                                            arguments: words,
                                                            suite: [node.name, suite].filter(String.isNonEmpty).join('.'),
                                                        });
                                                        const row = Plugin.bench(context, {
                                                            weight: context.cores,
                                                            toolchain: WORKLOADS,
                                                            dependsOn: [buildName],
                                                            inputs: readInputs(inputs, 'default', '^default', context.platformInput),
                                                            options: {
                                                                project: node.file,
                                                                ...configured(Array.findFirst(benchmarks, ({ configuration }) => configuration === node.evaluated.configuration).pipe(Option.getOrElse(() => Array.headNonEmpty(benchmarks)))),
                                                                outputDir: context.resolveOutput(options.benchOutputPath ?? posix.join(node.artifacts, 'bench', '{projectName}'), node.root, node.name),
                                                                ...(node.benchHost !== null && { benchHost: node.benchHost }),
                                                            },
                                                            configurations: {
                                                                ...Record.fromIterableWith(
                                                                    benchProfiles(node.benchHost ?? undefined).filter((profile) => profile !== 'default'),
                                                                    (profile) => [profile, { profile }] as const,
                                                                ),
                                                                ...Record.fromIterableWith(benchmarks, (benchmark) => [benchmark.configuration.toLowerCase(), configured(benchmark)] as const),
                                                            },
                                                            description: `Compares BenchmarkDotNet benchmarks of ${node.name} with the merge base`,
                                                        });
                                                        return [{ ...row, target: { ...row.target, cache: false } }];
                                                    },
                                                }),
                                                ...(node.packable
                                                    ? [
                                                          {
                                                              verb: 'pack',
                                                              release: node.released,
                                                              platforms: node.nativeRuntimes,
                                                              target: {
                                                                  ...compile(assembleInputs('default', '{projectRoot}/README.md'), ({ configuration, packed }) => ({
                                                                      command: ['msbuild', '-t:Pack', '-p:_IsPacking=true', '-p:NoBuild=true', `-p:Configuration=${configuration}`],
                                                                      outputs: [posix.join(escapeGlob(packed || node.root), '*.nupkg')],
                                                                  })),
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
                                    externalNodes: Record.fromIterableWith(node.packages, (reference): readonly [string, ProjectGraphExternalNode] => {
                                        const name = formatExternalName(reference);
                                        return [name, { type: 'nuget', name, data: { version: reference.version, packageName: reference.id, hash: reference.hash } }];
                                    }),
                                    edges: [
                                        ...node.references.map((reference): RawProjectGraphDependency => ({ source: node.root, target: reference.root, ...(reference.declared === node.file && reference.linked ? { type: DependencyType.static, sourceFile: node.file } : { type: DependencyType.implicit }) })),
                                        ...node.implicit.map(({ name }): RawProjectGraphDependency => ({ source: node.root, target: names[name] ?? configByName.get(name) ?? name, type: DependencyType.implicit })),
                                        ...node.packages.filter(({ direct }) => direct).map((reference): RawProjectGraphDependency => ({ source: node.root, target: formatExternalName(reference), type: DependencyType.implicit })),
                                        ...node.packages.flatMap((reference) => Array.flatMapNullishOr(reference.dependencies, (id) => locked.get(id.toLowerCase())).map((target): RawProjectGraphDependency => ({ source: formatExternalName(reference), target, type: DependencyType.static }))),
                                    ],
                                    ...stamp(node.root, { files: [node.file, ...ownImports, ...node.locks, ...solutions, ...closure.map(Struct.get('file'))], installed: node.restored.map((at) => resolve(workspaceRoot, at)) }),
                                    listings: [...listings, '**/*.{sln,slnx}'],
                                };
                            },
                        ],
                    ),
                };
                return (file: string) => results[file]?.() ?? stamp(posix.dirname(file), { files: [file] });
            }),
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
