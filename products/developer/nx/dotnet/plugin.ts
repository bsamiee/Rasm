import { readdirSync, statSync } from 'node:fs';
import { basename, posix } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, type ProjectGraphExternalNode, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Function, Option, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PROJECT_EXTENSIONS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const PROJECTS = `**/*{${PROJECT_EXTENSIONS.join(',')}}`;
const WORKLOADS = { variable: 'DOTNET_CLI_HOME', links: ['.dotnet/{*packs,sdk-manifests}'], copies: ['.dotnet/metadata/workloads/*/*/InstallState/default.json'] } as const;
const SDK_VERSION = { runtime: 'dotnet --version' } as const;
const COMPILER_CACHE = 'ROSLYN_CACHE_PATH';
const MACHINE_ENVIRONMENT: ReadonlySet<string> = new Set(['DOTNET_HOST_PATH', 'DOTNET_ROOT', COMPILER_CACHE]);
const TEST_ENVIRONMENT = ['FONTCONFIG_FILE', 'TESTINGPLATFORM_EXITCODE_IGNORE', 'TESTINGPLATFORM_EXIT_PROCESS_ON_UNHANDLED_EXCEPTION', 'TESTINGPLATFORM_DEADLINE', 'TESTINGPLATFORM_DEADLINE_STOP_MARGIN', 'TESTINGPLATFORM_DEADLINE_DUMP_MARGIN'];
const SAMPLE_ENVIRONMENT = ['CsCheck_Iter', 'CsCheck_Time', 'CsCheck_Replay', 'CsCheck_Threads', 'CsCheck_Seed', 'CsCheck_Sigma', 'CsCheck_Timeout', 'CsCheck_Ulps', 'CsCheck_WhereLimit', 'CsCheck_SingleLimit', 'CsCheck_AllocAll', 'CsCheck_WarmUp'];

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct(Struct.Record(['benchmarkPath', 'workloads'], Schema.optionalKey(Schema.NonEmptyString)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const literal = (path: string) => escapeGlob(path).replaceAll(',', '[,]');
const isProject = (file: string) => PROJECT_EXTENSIONS.includes(posix.extname(file).toLowerCase());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/*{${[...PROJECT_EXTENSIONS, '.slnx', '.sln'].join(',')}}`,
    options: Options,
    technology: 'dotnet',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options } = context;
        const [{ MSBuild }, { MsbuildAnalyzer }] = yield* Effect.promise(() => Promise.all([import('#/msbuild'), import('#/msbuild-analyzer')]));
        const solutions = context.configFiles.filter((file) => !isProject(file));
        const evaluation = yield* MSBuild.evaluate(context);
        const { program, stamp } = evaluation;
        const buildWeight = Option.getOrElse(yield* MsbuildAnalyzer.maxCpuCount, () => context.cores);
        const compilerCache = context.env(COMPILER_CACHE).pipe(
            Option.map((folder) => NxWorkspace.relativize(context.workspaceRoot, folder)),
            Option.filter(NxWorkspace.isWorkspacePath),
            Option.map(escapeGlob),
            Option.toArray,
        );
        const nodes = evaluation.nodes.map((node) => {
            const benchmarkPlacements = node.benchmarks.map((benchmark) => {
                const supportedPlatforms = benchmark.platform === '' ? node.platforms : Option.toArray(NxWorkspace.platform(benchmark.platform));
                const here = benchmark.host && (supportedPlatforms.some((host) => host === platform) || (benchmark.platform === '' && supportedPlatforms.length === 0));
                return { benchmark, here, systems: here ? supportedPlatforms : supportedPlatforms.filter((host) => host !== platform) };
            });
            const benches = Array.partition(
                benchmarkPlacements.filter(({ here, systems }) => !node.test && (here || systems.length > 0)),
                (placement) => (placement.here ? Result.succeed(placement) : Result.fail(placement)),
            ).flatMap((group) => Array.match(group, { onEmpty: () => [], onNonEmpty: (some) => [{ benchmarks: Array.map(some, ({ benchmark }) => benchmark), platforms: some.every(({ systems }) => systems.length > 0) ? Array.dedupe(some.flatMap(({ systems }) => systems)) : [] }] }));
            return { ...node, benches, root: posix.dirname(node.file), released: node.version !== null && node.packable };
        });
        const runnable = nodes.some(({ benches }) => benches.length > 0) ? yield* Effect.promise(() => import('#/executors/bench/executor')).pipe(Effect.map(({ benchExecutor }) => benchExecutor.runnable)) : undefined;
        const roots = Record.fromIterableWith(nodes, (node) => [node.root, node] as const);
        const selected = (node: (typeof nodes)[number], configuration: string) => node.declared.find((buildConfiguration) => buildConfiguration.configuration.toLowerCase() === configuration.toLowerCase());
        const rootsByName = new Map([...context.configFiles.filter(isProject).map((file) => [posix.parse(file).name, posix.dirname(file)] as const), ...nodes.map(({ name, root }) => [name, root] as const)]);
        const projectReferences = nodes.flatMap((node) => node.references.flatMap((reference) => Array.fromNullishOr(roots[reference.root]).map((target) => ({ ...reference, node, target }))));
        const projectReferencesOf = Map.groupBy(projectReferences, Struct.get('node'));
        const edges = projectReferences.map(({ node, target }) => [node, target] as const);
        const references = Traversal(nodes, edges);
        const compiled = Traversal(
            nodes,
            projectReferences.filter(Struct.get('linked')).map(({ node, target }) => [node, target] as const),
        );
        const copied = Traversal(
            nodes,
            projectReferences.filter((reference) => reference.linked && reference.copied).map(({ node, target }) => [node, target] as const),
        );
        const unreleased = Traversal(
            nodes,
            edges.filter(([, target]) => !target.released),
        );
        const released = nodes.filter(Struct.get('released'));
        const binders = Array.groupBy(released.flatMap(Struct.get('boundLibraries')), Function.identity);
        const bindingFiles = Array.dedupe(released.flatMap(({ file, imports }) => [file, ...imports])).map(escapeGlob);
        const solutionRoots = new Set(solutions.map((file) => posix.dirname(file)));
        const workloadOwner = UndefinedOr.map(options.workloads, (file) => NxWorkspace.ancestorsOrSelf(posix.dirname(file)).find((folder) => solutionRoots.has(folder)));
        const buildName = context.targetName('build');
        const packName = context.targetName('pack');
        const restore = (project: string, configurations: readonly string[], files: readonly string[], restored: readonly (typeof nodes)[number][], environment: readonly string[] = []) => {
            const stated = restored.flatMap(Struct.get('workloads'));
            const workloads = Array.match(Array.dedupe(stated.map(Struct.get('id'))), { onEmpty: Array.empty<never>, onNonEmpty: (ids) => [{ ids, sources: Array.dedupe(stated.flatMap(Struct.get('sources'))), pins: Array.fromNullishOr(options.workloads) }] });
            return {
                verb: 'restore',
                target: {
                    executor: context.executor('restore'),
                    weight: context.cores,
                    options: { project, ...Record.fromIterableWith(workloads, (request) => ['workloads', request] as const) },
                    configurations: Record.fromIterableWith(configurations, (configuration) => [configuration.toLowerCase(), { configuration }] as const),
                    inputs: [...Array.dedupe([project, ...files, ...workloads.flatMap(Struct.get('pins'))]).map((file) => NxWorkspace.fileset(file)), ...environment.map((env) => ({ env })), SDK_VERSION],
                    metadata: { description: [`Restores NuGet packages for ${posix.basename(project)}, writing its lock files outside CI`, ...workloads.map(({ ids }) => `installs ${ids.join(', ')}`)].join(' and ') },
                },
            };
        };
        const results = {
            ...Record.map(evaluation.solutions, (answer, file) => () => {
                const { inputs, upgrade, configurations } = answer;
                const members = answer.members.filter(NxWorkspace.isContained);
                const root = posix.dirname(file);
                const solution = posix.basename(file);
                const declared = Array.dedupe([file, ...inputs, ...members]).map((path) => NxWorkspace.fileset(path));
                const rollbackFile = workloadOwner === root ? options.workloads : undefined;
                return {
                    projects: {
                        [root]: {
                            name: context.readProjectName(root, posix.parse(file).name),
                            ...(compilerCache.length > 0 && { clean: { cachePatterns: compilerCache } }),
                            targets: [
                                restore(file, configurations, [...inputs, ...members], references.reachable(nodes.filter((node) => members.includes(node.file)))),
                                context.upgrade({
                                    weight: context.cores,
                                    options: { cwd: root, commands: [{ executor: context.executor('upgrade'), options: { solution: file, ...(rollbackFile !== undefined && { workloads: rollbackFile }) } }, { apply: ['dotnet', 'restore', solution, '--force-evaluate'] }] },
                                    inputs: Array.dedupe([...declared, ...[...upgrade, ...Array.fromNullishOr(rollbackFile)].map((path) => NxWorkspace.fileset(path))]),
                                    description: `Moves central package versions of ${solution} to the newest releases their ranges and consuming frameworks allow${rollbackFile === undefined ? '' : ` and the workload manifests ${rollbackFile} pins to the newest releases of their feature bands`}, then restores the moved versions and updates lock files`,
                                }),
                            ],
                        },
                    },
                    ...stamp(answer, file),
                };
            }),
            ...Record.fromIterableWith(nodes, (node) => [
                node.file,
                () => {
                    const closure = references.reachable([node]);
                    const releases = Array.flatMapNullishOr(unreleased.reachable([node]), Struct.get('releases'));
                    const inputs = Array.dedupe(closure.flatMap(Struct.get('inputs')));
                    const produced = (paths: readonly string[]) => Array.match(Array.dedupe(paths), { onEmpty: Array.empty<{ dependentTasksOutputFiles: string; transitive: boolean }>, onNonEmpty: (globs) => [{ dependentTasksOutputFiles: globs.length === 1 ? globs[0] : `{${globs.join(',')}}`, transitive: true }] });
                    const runtimeProjects = copied.reachable([node]);
                    const nativeAssets = runtimeProjects.flatMap(Struct.get('nativeAssets'));
                    const nativeInputs = nativeAssets.length > 0 ? produced(['**/bindings/*.digest', ...nativeAssets.flatMap(({ file }) => [literal(file), literal(`${file}.digest`)])]) : [];
                    const content = node.nativeContent.map((folder) => ({ target: buildName, projects: [posix.basename(folder)], configuration: posix.basename(posix.dirname(folder)) }));
                    const archives = platform === 'darwin' && node.nativeRuntimes.includes('darwin') ? Array.dedupe(node.implicit.map(Struct.get('name'))) : [];
                    const packers = Array.intersection(['darwin', 'linux'] as const, node.nativeRuntimes).slice(0, 1);
                    const linked = projectReferencesOf.get(node) ?? [];
                    const compiles = compiled.reachable([node], 'outgoing', true);
                    const compileInputs = [
                        ...(node.implicit.some(Struct.get('linked')) ? ['^default'] : []),
                        ...produced([
                            ...compiles.flatMap(Struct.get('assemblies')).map(literal),
                            ...linked
                                .filter((reference) => !reference.linked)
                                .flatMap(({ target }) => [target.evaluated, ...target.declared])
                                .flatMap(Struct.get('outputs'))
                                .flatMap((output) => [literal(output), `${literal(output)}/**`]),
                        ]),
                    ];
                    const compileFiles = [...node.inputs, ...compiles.flatMap(Struct.get('supplied'))];
                    const assembles = node.implicit.some(Struct.get('copied')) || runtimeProjects.length > 1;
                    const isConfigured = ({ configuration }: (typeof node.implicit)[number]) => configuration !== '';
                    const nativeBuilds = (projects: typeof closure) => {
                        const producers = projects.flatMap((project) => project.implicit.filter((dependency) => isConfigured(dependency) && project.nativeAssets.some((asset) => asset.project === dependency.name)));
                        return Array.dedupeWith(producers, (left, right) => left.name === right.name).map(({ name, configuration }) => ({ target: buildName, projects: [name], configuration }));
                    };
                    const natives = assembles && (node.platforms.length === 0 || node.platforms.some((system) => system === platform)) ? nativeBuilds(runtimeProjects) : [];
                    const unconfigured = [...linked.map(({ target }) => target.name), ...node.implicit.filter(Predicate.not(isConfigured)).map(Struct.get('name'))];
                    const prerequisites = [...(content.length > 0 || node.implicit.some(isConfigured) ? unconfigured.map((name) => ({ target: buildName, projects: [name] })) : [`^${buildName}`]), ...natives];
                    const build = node.publishable ? (['-t:Publish', '-p:_IsPublishing=true'] as const) : (['-t:Build'] as const);
                    const hosted = node.testHost !== null;
                    const guest = platform === 'darwin' && node.testHost === 'rhino' && node.platforms.includes('win32') && selected(node, 'Headless') !== undefined;
                    const containers = node.packages.includes('Testcontainers');
                    const runtimeHost = node.testHost ?? node.benchHost;
                    const compilerDependencies = Record.keys(Record.filter(Array.groupBy(node.references, Struct.get('root')), (links) => links.every((reference) => !reference.linked && reference.namedOutput))).toSorted();
                    const installed = Array.dedupe(closure.flatMap(Struct.get('externalPaths'))).toSorted();
                    const external: readonly ProjectGraphExternalNode[] = Array.match(installed, {
                        onEmpty: Array.empty,
                        onNonEmpty: (paths) => {
                            const digest = hashObject(paths.map((path) => [basename(path), statSync(path, { throwIfNoEntry: false })?.isDirectory() === true ? readdirSync(path).toSorted() : Plugin.installedFileHash(path)]));
                            return [{ name: `msbuild:${node.name}`, type: 'msbuild', data: { packageName: node.name, version: digest, hash: digest } }];
                        },
                    });
                    const runtimeInputs = (commands: readonly string[]) =>
                        Array.dedupe(commands)
                            .filter((runtime) => runtime !== SDK_VERSION.runtime)
                            .map((runtime) => ({ runtime }));
                    const baseInputs: NonNullable<TargetConfiguration['inputs']> = [
                        ...[...(node.root === '.' ? [] : node.bases), ...(node.test ? [node.testResults] : [])]
                            .values()
                            .map((path) => posix.relative(node.root, path))
                            .filter((path) => path !== '' && NxWorkspace.isContained(path))
                            .map((path) => `!${posix.join('{projectRoot}', escapeGlob(path), '**')}`),
                        SDK_VERSION,
                        ...Array.dedupe(closure.flatMap(Struct.get('environment')))
                            .filter((name) => !NxWorkspace.isMachineVariable(name) && !MACHINE_ENVIRONMENT.has(name.toUpperCase()) && !Option.exists(context.env(name), NxWorkspace.isStorePath))
                            .map((name) => ({ env: name })),
                        ...(external.length > 0 ? [{ externalDependencies: external.map(Struct.get('name')) }] : []),
                        ...runtimeInputs(node.runtime),
                    ];
                    const readInputs = (files: readonly string[], ...rows: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => [...rows, ...baseInputs, ...Array.dedupe(files).map((input) => posix.join('{workspaceRoot}', input))];
                    const configure = (settings: (buildConfiguration: (typeof node)['evaluated']) => object) => ({
                        options: settings(node.evaluated),
                        configurations: Record.fromIterableWith(node.declared, (buildConfiguration) => [buildConfiguration.configuration.toLowerCase(), settings(buildConfiguration)] as const),
                    });
                    const compile = (hashed: NonNullable<TargetConfiguration['inputs']>, command: (buildConfiguration: (typeof node)['evaluated']) => object): TargetConfiguration => ({
                        executor: context.executor('build'),
                        weight: buildWeight,
                        ...configure((buildConfiguration) => ({
                            project: node.file,
                            buildProjectReferences: false,
                            solution: Record.fromIterableWith(closure, (each) => [each.file, { configuration: (selected(each, buildConfiguration.configuration) ?? each.evaluated).configuration, platform: each.platform }] as const),
                            ...command(buildConfiguration),
                        })),
                        cache: true,
                        inputs: [...hashed, ...program],
                    });
                    const supportsFormatting = posix.extname(node.file).toLowerCase() !== '.fsproj';
                    const nested = closure.filter(({ root }) => root !== node.root && NxWorkspace.isContained(posix.relative(node.root, root))).map(({ root }) => `${root}/`);
                    const sources = [`${node.root}/`, ...node.inputs.filter((input) => ['.cs', '.vb'].includes(posix.extname(input).toLowerCase())).map((input) => input.replaceAll('\\', ''))];
                    const format = (...command: readonly [string, ...string[]]) => ({
                        executor: context.executor('format'),
                        weight: buildWeight,
                        options: { project: node.file, sources, nested, command },
                        configurations: Record.fromIterableWith(node.declared, ({ configuration }) => [configuration.toLowerCase(), { configuration: { name: configuration, projects: closure.filter((each) => selected(each, configuration) !== undefined).map(Struct.get('file')) } }] as const),
                    });
                    const cleanPatterns = Array.dedupe([...(String.isNonEmpty(node.artifactsName) ? [posix.join(escapeGlob(node.artifacts), '*', escapeGlob(node.artifactsName))] : node.bases), ...(node.test && String.isNonEmpty(node.testResults) ? [node.testResults] : [])]);
                    const ownImports = Array.dedupe(closure.flatMap(Struct.get('imports')));
                    const stamped = stamp(node, node.file, { files: [...closure.map(Struct.get('file')), ...ownImports], listings: releases.flatMap((notes) => Record.values(notes)), installed });
                    const analyzerReleaseFiles = Array.fromNullishOr(node.releases).flatMap((notes) => Record.values(notes).map(escapeGlob));
                    const hostIndependent = node.portable && node.implicit.length === 0 && node.nativeRuntimes.length === 0 && node.externalPaths.length === 0 && runtimeHost === null && !node.publishable && !node.test && node.checks.length === 0;
                    const hostInputs = hostIndependent ? [] : [context.platformInput];
                    const formatInputs = readInputs(compileFiles, 'default', ...compileInputs);
                    const closureRuntime = runtimeInputs(closure.flatMap(Struct.get('runtime'))).filter(({ runtime }) => !node.runtime.includes(runtime));
                    const assembleInputs = (...owned: readonly string[]) => readInputs([...inputs, ...analyzerReleaseFiles], ...owned, '^default', context.platformInput, ...nativeInputs, ...closureRuntime);
                    return {
                        projects: {
                            [node.root]: {
                                name: node.name,
                                projectType: node.projectType,
                                tags: node.released ? node.boundLibraries.filter((library) => (binders[library]?.length ?? 0) > 1) : [],
                                metadata: {
                                    technologies: ['dotnet', node.language],
                                    ...(node.platforms.length > 0 && { platforms: node.platforms }),
                                    ...(runtimeHost !== null && { host: runtimeHost }),
                                    ...(compilerDependencies.length > 0 && { compilerDependencies }),
                                    ...(containers && { channels: ['containers' as const] }),
                                },
                                ...(cleanPatterns.length > 0 && { clean: { patterns: cleanPatterns } }),
                                ...(node.released && { release: { version: { versionActionsOptions: { manifests: [posix.basename(node.file)], releases, packs: node.implicit.map(Struct.get('name')) } } } }),
                                targets: [
                                    restore(node.file, node.declared.map(Struct.get('configuration')), [...closure.flatMap(({ file, locks, assets }) => [file, ...locks, assets]), ...ownImports], closure, Array.dedupe(closure.flatMap(Struct.get('environment')))),
                                    {
                                        verb: 'build',
                                        target: {
                                            ...compile(assembles ? assembleInputs('default') : readInputs([...compileFiles, ...analyzerReleaseFiles], 'default', ...hostInputs, ...compileInputs), ({ configuration, outputs, documents }) => ({
                                                command: ['msbuild', ...build, `-p:Configuration=${configuration}`],
                                                outputs: [...outputs.map(escapeGlob), ...documents],
                                            })),
                                            cache: runtimeHost === null,
                                            dependsOn: prerequisites,
                                            metadata: { description: `${node.publishable ? 'Publishes' : 'Builds'} ${node.name} with MSBuild` },
                                        },
                                    },
                                    ...(supportsFormatting
                                        ? [
                                              {
                                                  verb: 'check',
                                                  merge: true,
                                                  platforms: node.evaluated.platforms,
                                                  target: { ...format('format', 'style', '--verify-no-changes'), cache: true, dependsOn: [buildName], inputs: [...formatInputs, ...hostInputs], metadata: { description: `Reports ${node.name} build diagnostics and checks IDE style` } },
                                              },
                                              { verb: 'fix', target: { ...format('format'), parallelism: false, dependsOn: prerequisites, inputs: formatInputs, metadata: { description: `Applies formatting, style, and analyzer fixes to ${node.name}` } } },
                                          ]
                                        : []),
                                    ...(node.checks.length > 0 || !supportsFormatting
                                        ? [
                                              {
                                                  verb: 'check',
                                                  technology: 'msbuild',
                                                  merge: true,
                                                  platforms: node.checks
                                                      .map(Struct.get('platforms'))
                                                      .filter(Array.isReadonlyArrayNonEmpty)
                                                      .reduce<readonly (typeof NxWorkspace.Platform.Type)[]>((sharedPlatforms, systems, index) => (index === 0 ? systems : Array.intersection(sharedPlatforms, systems)), []),
                                                  target: {
                                                      executor: context.nxExecutor('run'),
                                                      cache: true,
                                                      dependsOn: [buildName],
                                                      inputs: [...formatInputs, ...(node.checks.length > 0 ? ['^default', context.platformInput] : hostInputs)],
                                                      ...configure(({ configuration }) => ({ commands: node.checks.map(({ target }) => ({ command: ['dotnet', 'msbuild', node.file, '-restore', `-t:${target}`, `-p:Configuration=${configuration}`] as const, env: MsbuildAnalyzer.environment })) })),
                                                      metadata: { description: [`Reports ${node.name} build diagnostics`, ...Array.match(node.checks, { onEmpty: () => [], onNonEmpty: (checks) => [`runs ${checks.map(Struct.get('target')).join(', ')}`] })].join(' and ') },
                                                  },
                                              },
                                          ]
                                        : []),
                                    ...(node.test
                                        ? [
                                              {
                                                  verb: hosted ? 'test-host' : 'test',
                                                  platforms: node.platforms,
                                                  randomSeed: { flags: ['--seed'] },
                                                  toolchain: WORKLOADS,
                                                  target: {
                                                      executor: context.executor('test'),
                                                      weight: context.cores,
                                                      ...configure(({ configuration, platforms }) => ({ project: node.file, configuration, resultsDirectory: posix.join(node.testResults, configuration), ...(guest && { windows: platforms.length === 0 || platforms.includes('win32') ? 'auto' : 'off' }) })),
                                                      dependsOn: [buildName, ...(node.testPackages.length > 0 ? [{ projects: [...node.testPackages], target: packName }] : [])],
                                                      cache: !hosted,
                                                      parallelism: !hosted,
                                                      inputs: readInputs(node.testInputs, 'default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, ...[...TEST_ENVIRONMENT, ...(node.packages.includes('CsCheck') ? SAMPLE_ENVIRONMENT : [])].map((env) => ({ env }))),
                                                      outputs: ['{options.resultsDirectory}'],
                                                      metadata: { description: `Runs ${hosted ? `${node.testHost} host ` : ''}tests of ${node.name}` },
                                                  },
                                              },
                                          ]
                                        : []),
                                    ...node.benches.map(({ benchmarks, platforms }) => {
                                        const measured = (benchmark: (typeof benchmarks)[number]) => ({
                                            configuration: benchmark.configuration,
                                            frameworks: Array.dedupe(benchmarks.filter((each) => each.configuration === benchmark.configuration).map(Struct.get('framework'))),
                                            arguments: benchmark.arguments,
                                            suite: [node.name, benchmark.suite].filter(String.isNonEmpty).join('.'),
                                        });
                                        const row = Plugin.bench(context, {
                                            weight: context.cores,
                                            toolchain: WORKLOADS,
                                            dependsOn: [buildName],
                                            inputs: readInputs(inputs, 'default', '^default', context.platformInput),
                                            options: {
                                                project: node.file,
                                                ...measured(benchmarks.find(({ configuration }) => configuration === node.evaluated.configuration) ?? Array.headNonEmpty(benchmarks)),
                                                outputPath: context.resolveOutput(options.benchmarkPath ?? posix.join(node.artifacts, 'bench', '{projectName}'), node.root, node.name),
                                                ...(node.benchHost !== null && { benchHost: node.benchHost }),
                                            },
                                            configurations: {
                                                ...Record.fromIterableWith(
                                                    (runnable?.(node.benchHost ?? undefined).profiles ?? []).filter((profile) => profile !== 'default'),
                                                    (profile) => [profile, { profile }] as const,
                                                ),
                                                ...Record.fromIterableWith(benchmarks, (benchmark) => [benchmark.configuration.toLowerCase(), measured(benchmark)] as const),
                                            },
                                            description: `Compares BenchmarkDotNet benchmarks of ${node.name} with the merge base`,
                                        });
                                        return { ...row, platforms };
                                    }),
                                    ...(node.packable
                                        ? [
                                              {
                                                  verb: 'pack',
                                                  release: node.released,
                                                  platforms: packers,
                                                  target: {
                                                      ...compile(
                                                          [...assembleInputs('default', '{projectRoot}/README.md'), ...produced(node.nativeContent.map((folder) => posix.join(literal(folder), '**/*'))), ...(archives.length > 0 ? [{ dependentTasksOutputFiles: '**/*.mtl4archive' }] : [])],
                                                          ({ configuration, packed }) => ({ command: ['msbuild', '-t:Pack', '-p:_IsPacking=true', '-p:NoBuild=true', `-p:Configuration=${configuration}`], outputs: [posix.join(escapeGlob(packed || node.root), '*.nupkg')] }),
                                                      ),
                                                      dependsOn: [buildName, ...nativeBuilds([node]), ...content, ...(archives.length > 0 ? [{ projects: archives, target: context.targetName('archive') }] : [])],
                                                      metadata: { description: `Packs ${node.name} into a NuGet package` },
                                                  },
                                              },
                                              ...(node.released
                                                  ? [
                                                        {
                                                            ...context.publish({ dependsOn: [packName], files: ['**/[!.]*.nupkg'], options: { commands: [['dotnet', 'nuget', 'push', '{args.file}', '--skip-duplicate']], credentials: ['NUGET_API_KEY'] }, description: `Publishes ${node.name} NuGet packages` }),
                                                            platforms: packers,
                                                        },
                                                    ]
                                                  : []),
                                          ]
                                        : []),
                                ].map((row) => ({ ...row, configurations: node.configurationPlatforms })),
                            },
                        },
                        externalNodes: Record.fromIterableBy(external, Struct.get('name')),
                        edges: [
                            ...external.map(({ name }): RawProjectGraphDependency => ({ source: node.root, target: name, type: DependencyType.implicit })),
                            ...node.references.map((reference): RawProjectGraphDependency => ({ source: node.root, target: reference.root, ...(reference.declared === node.file && reference.linked ? { type: DependencyType.static, sourceFile: node.file } : { type: DependencyType.implicit }) })),
                            ...Array.dedupe([...node.implicit.map(Struct.get('name')), ...content.flatMap(Struct.get('projects'))]).map((name): RawProjectGraphDependency => ({ source: node.root, target: rootsByName.get(name) ?? name, type: DependencyType.implicit })),
                        ],
                        ...stamped,
                        ...(node.boundLibraries.length > 0 && { sources: [...stamped.sources, ...bindingFiles], listings: [...stamped.listings, PROJECTS] }),
                    };
                },
            ]),
        };
        return (file: string) => results[file]?.() ?? evaluation.refuse(file);
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
