import { existsSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration, type TargetDependencyConfig } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Effect, Option, Order, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const DESCRIPTOR_GLOB = '**/*.{uproject,uplugin}';
const PLUGIN_GLOB = '**/*.uplugin';

// --- [TYPES] ---------------------------------------------------------------------------

type Descriptor = Data.TaggedEnum<{
    Project: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest; readonly probe: Effect.Success<ReturnType<typeof Engine.probe>> };
    Plugin: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest };
}>;

type ProjectDescriptor = Data.TaggedEnum.Value<Descriptor, 'Project'>;
type PluginDescriptor = Data.TaggedEnum.Value<Descriptor, 'Plugin'>;
type NativeInstall = { readonly targets: readonly Plugin['TargetRow'][]; readonly sources: readonly string[]; readonly installed: readonly string[] };

const Descriptor = Data.taggedEnum<Descriptor>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const folders = ({ AdditionalPluginDirectories }: Manifest) => ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)];
const loaded = ({ probe }: ProjectDescriptor) => Option.toArray(probe.engine);
const releases = (loader: ProjectDescriptor) => Array.match(loaded(loader), { onEmpty: () => Option.toArray(Engine.release(loader.manifest.EngineAssociation)), onNonEmpty: Array.map(Struct.get('version')) });
const unique = <A extends string>(items: readonly A[]) => Array.dedupe(items).toSorted();
const dep = (projects: readonly string[], target: string): TargetDependencyConfig[] => {
    const names = unique(projects);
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
    nodes: Effect.fnUntraced(function* (_missed, { workspaceRoot, cores, configFiles, options, executor, targetName, input, isProject, readProjectName, glob, resolveOutput, platformInput }) {
        const descriptors = Array.getSomes(
            yield* Effect.forEach(
                Array.sort(configFiles, Order.String),
                Effect.fnUntraced(function* (file) {
                    const manifest = yield* NxWorkspace.decodeFile(Manifest.Json, file, { root: workspaceRoot });
                    const { dir, name, ext } = posix.parse(file);
                    const located = { file, root: dir || '.', name, manifest };
                    return manifest.Installed ? Option.none<Descriptor>() : Option.some(ext === '.uproject' ? Descriptor.Project({ ...located, probe: yield* Engine.probe(join(workspaceRoot, file), manifest.EngineAssociation) }) : Descriptor.Plugin(located));
                }),
                { concurrency: 'unbounded' },
            ),
        );
        const plugins = descriptors.filter(Descriptor.$is('Plugin'));
        const nestedByRoot = Record.fromEntries(
            yield* Effect.forEach(
                plugins,
                ({ root }) => {
                    const pattern = posix.join(escapeGlob(root), '**/{project,package}.json');
                    return Effect.map(glob([pattern]), ([found = []]) => {
                        const manifests = found.filter((at) => posix.dirname(at) !== root && isProject(posix.dirname(at))).toSorted();
                        return [root, { pattern, manifests, roots: unique(manifests.map(posix.dirname)) }] as const;
                    });
                },
                { concurrency: 'unbounded' },
            ),
        );
        const uses = Array.cartesianWith(plugins, descriptors, (used, user) => ({
            used,
            user,
            contained: Descriptor.$is('Project')(user) && folders(user.manifest).some((folder) => NxWorkspace.isContained(posix.relative(posix.join(user.root, folder), used.root))) && !user.manifest.Plugins.some(({ name, enabled }) => !enabled && name === used.name),
            referenced: used !== user && user.manifest.Plugins.some(({ name, enabled }) => enabled && name === used.name),
        })).filter(({ contained, referenced }) => contained || referenced);
        const containedIn = (used: Descriptor, user: Descriptor) => uses.some((edge) => edge.contained && edge.used === used && edge.user === user);
        const graph = Reach(
            descriptors,
            uses.map(({ used, user }) => [used, user] as const),
        );
        const loadersOf = (descriptor: Descriptor) => Array.sortWith(graph.reach([descriptor]).filter(Descriptor.$is('Project')), Struct.get('file'), Order.String);
        const outputOf = (root: string, name = readProjectName(root)) => {
            const resolved = resolveOutput(options.outputPath, root, name);
            return resolved === '.' ? posix.join(root, 'Saved') : resolved;
        };
        const build = targetName('build');
        const install = targetName('install');
        const unreal = executor('unreal');
        const row = (verb: string, description: string, target: TargetConfiguration, release?: boolean): Plugin['TargetRow'] => ({ verb, ...(release !== undefined && { release }), target: { executor: unreal, parallelism: false, ...target, metadata: { description } } });
        const packageRoots = unique(plugins.flatMap(({ manifest }) => Record.values(manifest.nx.packages).map(Struct.get('root'))));
        const { prefixes, installs } = yield* Array.match(packageRoots, {
            onEmpty: () => Effect.succeed({ prefixes: Array.empty<{ readonly owner: PluginDescriptor; readonly loader: ProjectDescriptor; readonly root: string; readonly target: string; readonly folder: string; readonly destination: string }>(), installs: Record.empty<string, NativeInstall>() }),
            onNonEmpty: Effect.fnUntraced(function* (allRoots) {
                const [{ CMakeTree }, { CMakeLists }] = yield* Effect.all([Effect.promise(() => import('@rasm/nx-cpp/cmake-tree')), Effect.promise(() => import('@rasm/nx-cpp/cmake-lists'))], { concurrency: 'unbounded' });
                const infoByRoot = Record.fromIterableWith(allRoots, (root) => {
                    const tree = NxWorkspace.ancestorsOrSelf(root).find((at) => existsSync(join(workspaceRoot, at, 'CMakePresets.json'))) ?? root;
                    const name = Option.getOrElse(Option.liftPredicate(readProjectName(root, ''), String.isNonEmpty), () => {
                        const file = posix.join(root, CMakeLists.filename);
                        const declared = existsSync(join(workspaceRoot, file)) ? new CMakeLists({ text: readFileSync(join(workspaceRoot, file), 'utf-8'), file }).commands.find((command) => command.name === 'project')?.words[0]?.value : undefined;
                        return readProjectName(root, declared !== undefined && !declared.includes('$') ? declared : undefined);
                    });
                    return [root, { tree, name }] as const;
                });
                const rows = plugins.flatMap((owner) =>
                    Record.toEntries(owner.manifest.nx.packages).flatMap(([at, { root, configuration }]) =>
                        loadersOf(owner).flatMap((loader) =>
                            releases(loader).map((release) => ({ owner, loader, root, configuration, release, target: `${install}--${configuration}-${release}`, folder: posix.join(outputOf(root, infoByRoot[root]?.name), 'prefix', configuration), destination: posix.join(owner.root, at) })),
                        ),
                    ),
                );
                const presetsByTree = Record.fromEntries(yield* Effect.forEach(unique(Record.values(infoByRoot).map(Struct.get('tree'))), (tree) => Effect.map(new CMakeTree({ workspaceRoot, tree }).presets, (presets) => [tree, presets] as const), { concurrency: 'unbounded' }));
                const portsByKey = Record.fromEntries(
                    yield* Effect.forEach(
                        Array.dedupeWith(
                            rows.map(({ root, configuration }) => [infoByRoot[root]?.tree ?? root, configuration] as const),
                            ([t1, c1], [t2, c2]) => t1 === t2 && c1 === c2,
                        ),
                        ([tree, configuration]) => Effect.flatMap(Effect.fromNullishOr(presetsByTree[tree]), (presets) => Effect.map(presets.ports(configuration), ({ sources }) => [`${tree}\0${configuration}`, sources.filter(NxWorkspace.isContained)] as const)),
                        { concurrency: 'unbounded' },
                    ),
                );
                const byRoot = Record.fromEntries(
                    yield* Effect.forEach(
                        Record.toEntries(Array.groupBy(rows, Struct.get('root'))),
                        Effect.fnUntraced(function* ([root, grouped]) {
                            const { tree, name: memberName } = yield* Effect.fromNullishOr(infoByRoot[root]);
                            const presets = yield* Effect.fromNullishOr(presetsByTree[tree]);
                            const manifests = ['project.json', 'package.json', CMakeLists.filename].map((file) => posix.join(root, file)).filter((at) => existsSync(join(workspaceRoot, at)));
                            const trackedPresets = new Set(presets.tracked);
                            const presetInputs = Record.keys(presets.read)
                                .filter(NxWorkspace.isContained)
                                .map((at) => (trackedPresets.has(at) ? NxWorkspace.fileset(at) : { fileset: NxWorkspace.fileset(at), includeIgnored: true }));
                            const installedPresets = Array.difference(Array.dedupe([presets.user, ...Record.keys(presets.read)]), presets.tracked).map((at) => join(workspaceRoot, at));
                            const targets = Record.collect(Array.groupBy(grouped, Struct.get('target')), (name, held) => {
                                const [{ configuration, release, folder }] = held;
                                const hosts = unique(held.map(({ loader }) => loader.file));
                                const digests = unique(held.flatMap(({ loader }) => loaded(loader)).map(Struct.get('digest')));
                                const sources = portsByKey[`${tree}\0${configuration}`] ?? [];
                                const files = unique(sources).filter(NxWorkspace.isContained);
                                const target: TargetConfiguration = {
                                    executor: unreal,
                                    cache: true,
                                    weight: cores,
                                    parallelism: false,
                                    options: { hosts, prefix: { tree, configuration, folder } },
                                    inputs: [input(root), `^${input(root)}`, platformInput, ...CMakeTree.identity.map((env) => ({ env })), { runtime: 'cmake --version' }, ...presetInputs, ...files.map((at) => NxWorkspace.fileset(at)), ...(digests.length > 0 ? [{ runtime: `echo ${digests.join(':')}` }] : [])],
                                    outputs: [NxWorkspace.fileset(folder, release)],
                                    metadata: { description: `Installs ${memberName} into a prefix through CMake preset ${configuration} for Unreal Engine ${release}` },
                                };
                                return { row: { name, target } satisfies Plugin['TargetRow'], sources };
                            });
                            return [root, { targets: targets.map(Struct.get('row')), sources: [...presets.tracked, ...manifests, ...targets.flatMap(Struct.get('sources'))], installed: installedPresets }] as const;
                        }),
                        { concurrency: 'unbounded' },
                    ),
                );
                return { prefixes: rows, installs: byRoot };
            }),
        });
        const byFile = new Map(descriptors.map((descriptor) => [descriptor.file, descriptor] as const));
        return (file: string) =>
            UndefinedOr.match(byFile.get(file), {
                onUndefined: () => ({ projects: {}, sources: [escapeGlob(file)] }),
                onDefined: (descriptor) => {
                    const { root, name, manifest } = descriptor;
                    const base = posix.basename(file);
                    const dependencies = uses.filter(({ user }) => user === descriptor);
                    const contained = new Set(dependencies.filter(Struct.get('contained')).map(Struct.get('used')));
                    const transitive = graph.reach([descriptor], 'incoming', true).filter(Descriptor.$is('Plugin'));
                    const loaders = loadersOf(descriptor);
                    const digests = unique(loaders.flatMap(loaded).map(Struct.get('digest')));
                    const engines = Array.sort(Array.dedupe([...loaders.flatMap(releases), ...Option.toArray(Engine.release(manifest.EngineVersion))]), Engine.order);
                    const output = outputOf(root, name);
                    const sourceInput = input(root);
                    const baseInputs = [sourceInput, `^${sourceInput}`, platformInput];
                    const editor = { descriptor: file, hosts: loaders.map(Struct.get('file')), ...(digests.length > 0 && { engineIdentity: digests.join(':') }) };
                    const implicitDependencies = unique(dependencies.map(({ used }) => used.name));
                    const stage = (owners: readonly PluginDescriptor[], inputs: readonly NonNullable<TargetConfiguration['inputs']>[number][]) => {
                        const staged = prefixes.filter(({ owner, loader }) => owners.includes(owner) && loaders.includes(loader));
                        const producers = Array.dedupeWith(staged, (one, other) => one.root === other.root && one.target === other.target).map((prefix): TargetDependencyConfig => ({ projects: [NxWorkspace.projectAt(prefix.root)], target: prefix.target }));
                        const packages = Record.fromIterableWith(staged, ({ destination, folder }) => [destination, folder]);
                        return {
                            producers,
                            compiling: { ...editor, ...(staged.length > 0 && { packages }) },
                            stagedSources: unique(staged.map(Struct.get('root'))).flatMap((at) => (installs[at]?.sources ?? []).map(escapeGlob)),
                            compiled: (extra: readonly TargetDependencyConfig[]) => {
                                const dependsOn = [...extra, ...producers];
                                return { cache: true, weight: cores, inputs: [...inputs, ...(producers.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : [])], ...(dependsOn.length > 0 && { dependsOn }) };
                            },
                        };
                    };
                    const facts = Descriptor.$match(descriptor, {
                        Project: () => {
                            const { compiling, stagedSources, compiled } = stage([...contained], baseInputs);
                            const step = compiled(dep(transitive.filter((each) => !contained.has(each)).map(Struct.get('name')), install));
                            const pluginDirs = folders(manifest);
                            const resolvedDirs = pluginDirs.flatMap((folder) => {
                                const resolved = posix.join(root, folder);
                                return NxWorkspace.isContained(resolved) ? [{ folder, resolved }] : [];
                            });
                            return {
                                platforms: Struct.keys(Engine.hosts),
                                hostTypes: Array.empty<string>(),
                                native: Record.empty<string, NativeInstall>(),
                                released: false,
                                edges: Array.empty<RawProjectGraphDependency>(),
                                sources: Array.dedupe([escapeGlob(file), PLUGIN_GLOB, ...stagedSources]),
                                listings: [PLUGIN_GLOB],
                                extraLoaders: Array.empty<ProjectDescriptor>(),
                                targets: [
                                    row('build', `Runs build of ${base} through UnrealBuildTool`, { ...step, outputs: [NxWorkspace.fileset(root, 'Binaries'), ...resolvedDirs.map(({ resolved }) => NxWorkspace.fileset(resolved, '**', 'Binaries'))], options: { ...compiling, arguments: ['Development'] } }),
                                    row('configure', `Runs configure of ${base} through UnrealBuildTool -Mode=GenerateClangDatabase`, {
                                        ...step,
                                        outputs: Array.dedupe([NxWorkspace.fileset(root, 'compile_commands.json'), ...resolvedDirs.filter(({ folder }) => !NxWorkspace.isContained(folder)).map(({ resolved }) => NxWorkspace.fileset(resolved, 'compile_commands.json'))]),
                                        options: { ...compiling, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: pluginDirs },
                                    }),
                                    row('check', `Runs check of ${base} through UnrealBuildTool -StaticAnalyzer=Default`, { ...step, options: { ...compiling, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] } }),
                                ],
                            };
                        },
                        Plugin: (own) => {
                            const nested = nestedByRoot[root];
                            const inputs = [...baseInputs, ...(nested?.roots.map((at) => ({ input: input(at), projects: readProjectName(at) })) ?? [])];
                            const { producers, compiling, stagedSources, compiled } = stage([own, ...transitive], inputs);
                            const hosts = loaders.filter((loader) => containedIn(own, loader));
                            const hostNames = unique(hosts.map(Struct.get('name')));
                            const users = loaders.filter((loader) => !hosts.includes(loader));
                            const builds = dep(hostNames, build);
                            const roots = unique(Record.values(manifest.nx.packages).map(Struct.get('root')));
                            const native = Struct.pick(installs, roots);
                            const released = String.isNonEmpty(manifest.VersionName ?? '') && digests.length > 0;
                            const allowed = Engine.platforms(manifest.SupportedTargetPlatforms);
                            const step = compiled(dep(transitive.map(Struct.get('name')), build));
                            const testExternal = dep(transitive.filter((each) => !loaders.every((loader) => containedIn(each, loader))).map(Struct.get('name')), install);
                            const checked = { cache: true, inputs: [...inputs, ...Record.keys(manifest.nx.packages).map((at) => ({ dependentTasksOutputFiles: posix.join('**', at, '**', '*') }))], dependsOn: [build] };
                            const packaging = { ...editor, dependencies: unique(transitive.map(Struct.get('file'))) };
                            return {
                                platforms: Array.match(manifest.Modules, { onEmpty: () => allowed, onNonEmpty: (modules) => unique(modules.flatMap(({ PlatformAllowList, PlatformDenyList }) => Engine.platforms(PlatformAllowList, PlatformDenyList))).filter((host) => allowed.includes(host)) }),
                                hostTypes: unique(manifest.Modules.flatMap(({ Type }) => Array.fromNullishOr(Type))),
                                native,
                                released,
                                edges: roots.map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                sources: Array.dedupe([
                                    DESCRIPTOR_GLOB,
                                    ...(nested?.manifests.map(escapeGlob) ?? []),
                                    ...roots.flatMap((at) => NxWorkspace.ancestorsOrSelf(at).map((folder) => escapeGlob(posix.join(folder, 'CMakePresets.json')))),
                                    ...stagedSources,
                                    ...Record.values(native).flatMap(Struct.get('sources')).map(escapeGlob),
                                ]),
                                listings: nested === undefined ? [] : [nested.pattern],
                                extraLoaders: prefixes.filter((prefix) => roots.includes(prefix.root)).map(Struct.get('loader')),
                                targets: [
                                    row('build', `Runs build of ${base} through AutomationTool BuildPlugin -StrictIncludes`, { ...step, outputs: [NxWorkspace.fileset(output, 'package')], options: { ...compiling, ...packaging, package: { folder: posix.join(output, 'package'), log: posix.join(output, 'log') } } }),
                                    row('check', `Checks ${base} through ${build} and Fab store rules`, { ...checked, options: { ...packaging, builds: posix.join(output, 'package'), checkFab: true } }),
                                    row('test', `Runs test of ${base} through UnrealEditor-Cmd Automation RunTests`, {
                                        ...step,
                                        inputs: [...step.inputs, ...loaders.map((loader) => ({ input: input(loader.root), projects: loader.name }))],
                                        dependsOn: [install, ...testExternal, ...producers],
                                        outputs: [NxWorkspace.fileset(output, 'report')],
                                        options: { ...compiling, arguments: ['Development'], report: posix.join(output, 'report') },
                                    }),
                                    row('pack', `Runs pack of ${base} through Fab store checks and per-engine zip archives`, { ...checked, outputs: [NxWorkspace.fileset(output, 'archive')], options: { ...packaging, builds: posix.join(output, 'package'), archive: posix.join(output, 'archive') } }, released),
                                    Array.match(users, {
                                        onEmpty: (): Plugin['TargetRow'] => ({ verb: 'install', target: { executor: 'nx:noop', dependsOn: builds, inputs: [], metadata: { description: `Builds ${hostNames.join(', ')}, where ${base} loads` } } }),
                                        onNonEmpty: () =>
                                            row('install', `Installs ${base} into the Plugins folder of each enabling Unreal project`, {
                                                dependsOn: [build, ...builds],
                                                inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                                options: { descriptor: file, hosts: editor.hosts, users: users.map(Struct.get('file')), builds: posix.join(output, 'package') },
                                            }),
                                    }),
                                ],
                            };
                        },
                    });
                    return {
                        projects: {
                            ...Record.map(facts.native, ({ targets }) => ({ targets })),
                            [root]: {
                                name,
                                metadata: { platforms: facts.platforms, ...(engines.length > 0 && { engines }), ...(facts.hostTypes.length > 0 && { hostTypes: facts.hostTypes }) },
                                ...(implicitDependencies.length > 0 && { implicitDependencies }),
                                ...(facts.released && { release: { version: { versionActionsOptions: { manifest: base } } } }),
                                ...(Array.isReadonlyArrayNonEmpty(loaders) && { targets: facts.targets }),
                            },
                        },
                        sources: facts.sources,
                        listings: facts.listings,
                        installed: unique([...[...loaders, ...facts.extraLoaders].flatMap(({ probe }) => probe.stampFiles), ...Record.values(facts.native).flatMap(Struct.get('installed'))]),
                        environment: Engine.environment,
                        edges: facts.edges,
                    };
                },
            });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
