import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration, type TargetDependencyConfig } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Function, Option, Order, Record, Result, Schema, String, Struct } from 'effect';
import { UnrealDescriptor } from '#/descriptor';
import { UnrealEngine } from '#/engine';

// --- [VALUES] --------------------------------------------------------------------------

const DESCRIPTOR_GLOB = '**/*.{uproject,uplugin}';

// --- [TYPES] ---------------------------------------------------------------------------

interface Descriptor {
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly manifest: UnrealDescriptor;
    readonly probe: Effect.Success<ReturnType<typeof UnrealEngine.probe>> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const folders = ({ AdditionalPluginDirectories }: UnrealDescriptor) => ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)];
const enginesOf = ({ probe }: Descriptor) => probe?.engines ?? [];
const releases = (loader: Descriptor) => Array.match(enginesOf(loader), { onEmpty: () => Option.toArray(UnrealEngine.parseVersion(loader.manifest.EngineAssociation)), onNonEmpty: Array.map(Struct.get('version')) });
const unique = <A extends string>(items: readonly A[]) => Array.dedupe(items).toSorted();
const dep = (projects: readonly Descriptor[], target: string): TargetDependencyConfig[] => {
    const names = unique(projects.map(Struct.get('name')));
    return names.length > 0 ? [{ projects: names, target }] : [];
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: DESCRIPTOR_GLOB,
    options: Schema.Struct({ outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}/Saved'))) }),
    technology: 'unreal',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (_missed, { workspaceRoot, cores, configFiles, options, executor, targetName, namedInput, isProject, readProjectName, glob, resolveOutput, platformInput }) {
        const read = yield* Effect.forEach(
            Array.sort(configFiles, Order.String),
            Effect.fnUntraced(function* (file) {
                const manifest = yield* NxWorkspace.decodeFile(UnrealDescriptor.Json, file, { root: workspaceRoot });
                const { dir, name, ext } = posix.parse(file);
                const probe = ext === '.uproject' ? yield* UnrealEngine.probe(join(workspaceRoot, file), manifest.EngineAssociation) : undefined;
                return { file, root: dir || '.', name, manifest, probe };
            }),
            { concurrency: 'unbounded' },
        );
        const descriptors: readonly Descriptor[] = read.filter(({ manifest }) => !manifest.Installed);
        const [projects, plugins] = Array.partition(descriptors, (descriptor) => (descriptor.probe === undefined ? Result.fail(descriptor) : Result.succeed(descriptor)));
        const uses = Array.cartesianWith(plugins, descriptors, (used, user) => ({
            used,
            user,
            contained: user.probe !== undefined && folders(user.manifest).some((folder) => NxWorkspace.isContained(posix.relative(posix.join(user.root, folder), used.root))) && !user.manifest.Plugins.some(({ name, enabled }) => !enabled && name === used.name),
            referenced: used !== user && user.manifest.Plugins.some(({ name, enabled }) => enabled && name === used.name),
        })).filter(({ contained, referenced }) => contained || referenced);
        const containedIn = (loadedPlugin: Descriptor, user: Descriptor) => uses.some((edge) => edge.contained && edge.used === loadedPlugin && edge.user === user);
        const graph = Traversal(
            descriptors,
            uses.map(({ used, user }) => [used, user] as const),
        );
        const loadersOf = (descriptor: Descriptor) => Array.intersection(projects, graph.reachable([descriptor]));
        const outputOf = (root: string, name: string) => {
            const resolvedOutput = resolveOutput(options.outputPath, root, name);
            return resolvedOutput === '.' ? posix.join(root, 'Saved') : resolvedOutput;
        };
        const build = targetName('build');
        const install = targetName('install');
        const unreal = executor('unreal');
        const row = (verb: string, description: string, target: TargetConfiguration, release = false): Plugin['TargetRow'] => ({ verb, release, target: { executor: unreal, parallelism: false, ...target, metadata: { description } } });
        const nativePackages = plugins.flatMap((owner) => Record.toEntries(owner.manifest.nx.packages).map(([packagePath, { root, configuration }]) => ({ owner, root, configuration, destination: posix.join(owner.root, packagePath) })));
        const preparedPackages = yield* nativePackages.length === 0
            ? Effect.succeed([])
            : Effect.gen(function* () {
                  const [{ CMakeTree }, { CMakeLists }] = yield* Effect.all([Effect.promise(() => import('@rasm/nx-cpp/cmake-tree')), Effect.promise(() => import('@rasm/nx-cpp/cmake-lists'))], { concurrency: 'unbounded' });
                  return yield* Effect.forEach(
                      Record.toEntries(Array.groupBy(nativePackages, Struct.get('root'))),
                      Effect.fnUntraced(function* ([root, packages]) {
                          const tree = NxWorkspace.ancestorsOrSelf(root).find((folder) => existsSync(join(workspaceRoot, folder, 'CMakePresets.json'))) ?? root;
                          const lists = yield* NxWorkspace.readOptional(join(workspaceRoot, root, CMakeLists.filename));
                          const projectWord = Option.map(lists, (text) => new CMakeLists({ text, file: posix.join(root, CMakeLists.filename) }).commands.find((command) => command.name === 'project')?.words[0]?.value);
                          const name = readProjectName(
                              root,
                              projectWord.pipe(
                                  Option.filter((word) => word?.includes('$') === false),
                                  Option.getOrUndefined,
                              ),
                          );
                          const presets = yield* new CMakeTree({ workspaceRoot, tree }).presets;
                          return yield* Effect.forEach(
                              packages,
                              Effect.fnUntraced(function* ({ owner, configuration, destination }) {
                                  const ports = (yield* presets.vcpkg(configuration)).sources.filter(NxWorkspace.isContained);
                                  const folder = posix.join(outputOf(root, name), 'prefix', configuration);
                                  const inputs = [namedInput(root), `^${namedInput(root)}`, platformInput, ...presets.inputs, ...unique(ports).map((port) => NxWorkspace.fileset(port))];
                                  return loadersOf(owner).flatMap((loader) =>
                                      releases(loader).map((release) => ({
                                          owner,
                                          loader,
                                          root,
                                          name,
                                          tree,
                                          configuration,
                                          release,
                                          target: `${install}--${configuration}-${release}`,
                                          folder,
                                          destination,
                                          inputs,
                                          sources: [posix.join(root, CMakeLists.filename), ...ports],
                                          ...Struct.pick(presets, ['installed', 'environment']),
                                      })),
                                  );
                              }),
                          );
                      }),
                      { concurrency: 'unbounded' },
                  );
              });
        const prefixes = preparedPackages.flat().flat();
        const installs = Record.map(Array.groupBy(prefixes, Struct.get('root')), (rows) => ({
            sources: rows.flatMap(Struct.get('sources')),
            installed: rows.flatMap(Struct.get('installed')),
            environment: rows.flatMap(Struct.get('environment')),
            targets: Record.collect(Array.groupBy(rows, Struct.get('target')), (target, targetRows): Plugin['TargetRow'] => {
                const [{ name, tree, configuration, release, folder, inputs }] = targetRows;
                const digests = unique(targetRows.flatMap(({ loader }) => enginesOf(loader)).map(Struct.get('digest')));
                return {
                    name: target,
                    target: {
                        executor: unreal,
                        cache: true,
                        weight: cores,
                        parallelism: false,
                        options: { projects: unique(targetRows.map(({ loader }) => loader.file)), prefix: { tree, configuration, folder } },
                        inputs: [...inputs, ...(digests.length > 0 ? [{ runtime: `echo ${digests.join(':')}` }] : [])],
                        outputs: [NxWorkspace.fileset(folder, release)],
                        metadata: { description: `Installs ${name} into a prefix through CMake preset ${configuration} for Unreal Engine ${release}` },
                    },
                };
            }),
        }));
        const byFile = new Map(descriptors.map((descriptor) => [descriptor.file, descriptor] as const));
        const describe = Effect.fnUntraced(function* (descriptor: Descriptor) {
            const { file, root, name, manifest, probe } = descriptor;
            const base = posix.basename(file);
            const isProjectFile = probe !== undefined;
            const pattern = posix.join(escapeGlob(root), '**/{project,package}.json');
            const nestedManifests = (isProjectFile ? [] : (yield* glob([pattern])).flat()).filter((path) => posix.dirname(path) !== root && isProject(posix.dirname(path))).toSorted();
            const dependencies = uses.filter(({ user }) => user === descriptor);
            const containedPlugins = new Set(dependencies.filter(Struct.get('contained')).map(Struct.get('used')));
            const transitive = Array.intersection(plugins, graph.reachable([descriptor], 'incoming', true));
            const loaders = loadersOf(descriptor);
            const digests = unique(loaders.flatMap(enginesOf).map(Struct.get('digest')));
            const engines = Array.sort(Array.dedupe([...loaders.flatMap(releases), ...Option.toArray(UnrealEngine.parseVersion(manifest.EngineVersion))]), UnrealEngine.order);
            const implicitDependencies = unique(dependencies.map(({ used }) => used.name));
            const modules = isProjectFile ? [] : manifest.Modules;
            const hostTypes = unique(modules.flatMap(({ Type }) => Array.fromNullishOr(Type)));
            const supportedPlatforms = UnrealEngine.platforms(manifest.SupportedTargetPlatforms);
            const platforms =
                modules.length === 0
                    ? supportedPlatforms
                    : Array.intersection(
                          supportedPlatforms,
                          modules.flatMap(({ PlatformAllowList, PlatformDenyList }) => UnrealEngine.platforms(PlatformAllowList, PlatformDenyList)),
                      );
            const roots = unique(Record.values(manifest.nx.packages).map(Struct.get('root')));
            const native = Struct.pick(installs, roots);

            const stagedPrefixes = prefixes.filter(({ owner, loader }) => (isProjectFile ? containedPlugins.has(owner) : owner === descriptor || transitive.includes(owner)) && loaders.includes(loader));
            const producers = Array.dedupeWith(stagedPrefixes, (one, other) => one.root === other.root && one.target === other.target).map((prefix): TargetDependencyConfig => ({ projects: [NxWorkspace.projectSelector(prefix.root)], target: prefix.target }));
            const prerequisites = [...(isProjectFile ? dep(Array.difference(transitive, [...containedPlugins]), install) : dep(transitive, build)), ...producers];
            const inputs = [namedInput(root), `^${namedInput(root)}`, platformInput, ...unique(nestedManifests.map(posix.dirname)).map((nestedRoot) => ({ input: namedInput(nestedRoot), projects: readProjectName(nestedRoot) }))];
            const step = { cache: true, weight: cores, inputs: [...inputs, ...(producers.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : [])], ...(prerequisites.length > 0 && { dependsOn: prerequisites }) };
            const editor = { descriptor: file, projects: loaders.map(Struct.get('file')), ...(digests.length > 0 && { engineDigest: digests.join(':') }) };
            const compileOptions = { ...editor, ...(stagedPrefixes.length > 0 && { prefixes: Record.fromIterableWith(stagedPrefixes, ({ destination, folder }) => [destination, folder]) }) };

            const pluginDirs = folders(manifest);
            const pluginFolders = pluginDirs.map((folder) => ({ folder, path: posix.join(root, folder) })).filter(({ path }) => NxWorkspace.isContained(path));
            const projectTargets = [
                row('build', `Runs build of ${base} through UnrealBuildTool`, { ...step, outputs: [NxWorkspace.fileset(root, 'Binaries'), ...pluginFolders.map(({ path }) => NxWorkspace.fileset(path, '**', 'Binaries'))], options: { ...compileOptions, buildArguments: ['Development'] } }),
                row('configure', `Runs configure of ${base} through UnrealBuildTool -Mode=GenerateClangDatabase`, {
                    ...step,
                    outputs: [root, ...pluginFolders.filter(({ folder }) => !NxWorkspace.isContained(folder)).map(Struct.get('path'))].map((path) => NxWorkspace.fileset(path, 'compile_commands.json')),
                    options: { ...compileOptions, buildArguments: ['DebugGame', '-Mode=GenerateClangDatabase'], compilationDatabaseFolders: pluginDirs },
                }),
                row('check', `Runs check of ${base} through UnrealBuildTool -StaticAnalyzer=Default`, { ...step, options: { ...compileOptions, buildArguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] } }),
            ];

            const [containing, enabling] = Array.partition(
                loaders,
                Result.liftPredicate((loader: Descriptor) => containedIn(descriptor, loader), Function.identity),
            );
            const isReleased = String.isNonEmpty(manifest.VersionName ?? '') && digests.length > 0;
            const output = outputOf(root, name);
            const packageFolder = posix.join(output, 'package');
            const packageOptions = { ...editor, dependencies: unique(transitive.map(Struct.get('file'))) };
            const checkTarget = { cache: true, inputs: [...inputs, ...Record.keys(manifest.nx.packages).map((packagePath) => ({ dependentTasksOutputFiles: posix.join('**', packagePath, '**', '*') }))], dependsOn: [build] };
            const external = transitive.filter((each) => !loaders.every((loader) => containedIn(each, loader)));
            const pluginTargets = [
                row('build', `Runs build of ${base} through AutomationTool BuildPlugin -StrictIncludes`, { ...step, outputs: [NxWorkspace.fileset(packageFolder)], options: { ...compileOptions, ...packageOptions, package: { folder: packageFolder, log: posix.join(output, 'log') } } }),
                row('check', `Checks ${base} through ${build} and Fab store rules`, { ...checkTarget, options: { ...packageOptions, packageFolder, checkFab: true } }),
                row('test', `Runs test of ${base} through UnrealEditor-Cmd Automation RunTests`, {
                    ...step,
                    inputs: [...step.inputs, ...loaders.map((loader) => ({ input: namedInput(loader.root), projects: loader.name }))],
                    dependsOn: [install, ...dep(external, install), ...producers],
                    outputs: [NxWorkspace.fileset(output, 'report')],
                    options: { ...compileOptions, buildArguments: ['Development'], report: posix.join(output, 'report') },
                }),
                row('pack', `Runs pack of ${base} through Fab store checks and per-engine zip archives`, { ...checkTarget, outputs: [NxWorkspace.fileset(output, 'archive')], options: { ...packageOptions, packageFolder, archive: posix.join(output, 'archive') } }, isReleased),
                enabling.length === 0
                    ? { verb: 'install', target: { executor: 'nx:noop', dependsOn: dep(containing, build), inputs: [], metadata: { description: `Builds ${unique(containing.map(Struct.get('name'))).join(', ')}, where ${base} loads` } } }
                    : {
                          ...row('install', `Installs ${base} into the Plugins folder of each enabling Unreal project`, {
                              dependsOn: [build, ...dep(containing, build)],
                              inputs: [{ dependentTasksOutputFiles: '**/*' }],
                              options: { descriptor: file, projects: editor.projects, enablingProjects: enabling.map(Struct.get('file')), packageFolder },
                          }),
                          local: true,
                      },
            ];
            return {
                projects: {
                    ...Record.map(native, ({ targets }) => ({ targets })),
                    [root]: {
                        name,
                        metadata: { platforms, ...(engines.length > 0 && { engines }), ...(hostTypes.length > 0 && { hostTypes }) },
                        ...(implicitDependencies.length > 0 && { implicitDependencies }),
                        ...(isReleased && { release: { version: { versionActionsOptions: { manifest: base } } } }),
                        ...(loaders.length > 0 && { targets: isProjectFile ? projectTargets : pluginTargets }),
                    },
                },
                folders: [...roots, ...stagedPrefixes.map(Struct.get('root'))],
                sources: [DESCRIPTOR_GLOB, ...(isProjectFile ? [] : [pattern]), ...[...roots.flatMap(NxWorkspace.ancestorsOrSelf).map((folder) => posix.join(folder, 'CMakePresets.json')), ...stagedPrefixes.flatMap(Struct.get('sources')), ...Record.values(native).flatMap(Struct.get('sources'))].map(escapeGlob)],
                installed: [...[...loaders, ...prefixes.filter((prefix) => roots.includes(prefix.root)).map(Struct.get('loader'))].flatMap(({ probe: engineProbe }) => engineProbe?.externalFiles ?? []), ...Record.values(native).flatMap(Struct.get('installed'))],
                environment: Array.dedupe([...UnrealEngine.environment, ...Record.values(native).flatMap(Struct.get('environment'))]),
                edges: roots.map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
            };
        });
        return Effect.fnUntraced(function* (file: string) {
            const descriptor = byFile.get(file);
            return yield* descriptor === undefined ? Effect.succeed({ projects: {} }) : describe(descriptor);
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
