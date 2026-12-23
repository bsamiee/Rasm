import { existsSync } from 'node:fs';
import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Effect, Option, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const extensions = { project: 'uproject', plugin: 'uplugin' };
const descriptorGlob = `**/*.{${Object.values(extensions).join(',')}}`;

// --- [TYPES] ---------------------------------------------------------------------------

type Descriptor = Data.TaggedEnum<{
    Project: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest; readonly probe: Effect.Success<ReturnType<typeof Engine.probe>> };
    Plugin: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest };
}>;

const Descriptor = Data.taggedEnum<Descriptor>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const folders = ({ AdditionalPluginDirectories }: Manifest) => ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)];

const loaded = ({ probe }: Data.TaggedEnum.Value<Descriptor, 'Project'>) => Option.toArray(probe.engine);
const majorMinor = (version: string | undefined) => Array.fromNullishOr(/^(?:UE_)?(?<release>\d+\.\d+)/v.exec(version?.trim() ?? '')?.groups?.['release']);

const releases = (loader: Data.TaggedEnum.Value<Descriptor, 'Project'>) => Array.match(loaded(loader), { onEmpty: () => majorMinor(loader.manifest.EngineAssociation), onNonEmpty: Array.map(Struct.get('version')) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: descriptorGlob,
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
                    return manifest.Installed ? Option.none<Descriptor>() : Option.some(ext === `.${extensions.project}` ? Descriptor.Project({ ...located, probe: yield* Engine.probe(join(workspaceRoot, file), manifest.EngineAssociation) }) : Descriptor.Plugin(located));
                }),
                { concurrency: 'unbounded' },
            ),
        );
        const pluginGlob = `**/*.${extensions.plugin}`;
        const plugins = descriptors.filter(Descriptor.$is('Plugin'));
        const nestedByRoot = Record.fromEntries(
            yield* Effect.forEach(
                plugins,
                ({ root }) => {
                    const pattern = posix.join(escapeGlob(root), '**/{project,package}.json');
                    return glob([pattern]).pipe(
                        Effect.map(([found = []]) => {
                            const manifests = found.filter((at) => posix.dirname(at) !== root && isProject(posix.dirname(at))).toSorted();
                            return [root, { pattern, manifests, roots: Array.dedupe(manifests.map(posix.dirname)).toSorted() }] as const;
                        }),
                    );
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
        const graph = Reach(
            descriptors,
            uses.map(({ used, user }) => [used, user] as const),
        );
        const loadersOf = (descriptor: Descriptor) => Array.sortWith(graph.reach([descriptor]).filter(Descriptor.$is('Project')), Struct.get('file'), Order.String);
        const outputOf = (root: string, name: string) => {
            const resolved = resolveOutput(options.outputPath, root, name);
            return resolved === '.' ? posix.join(root, 'Saved') : resolved;
        };
        const prefixes = plugins.flatMap((owner) =>
            Record.toEntries(owner.manifest.nx.packages).flatMap(([at, { root, configuration }]) =>
                loadersOf(owner).flatMap((loader) => releases(loader).map((release) => ({ owner, loader, root, configuration, release, target: `${targetName('install')}--${configuration}-${release}`, folder: posix.join(outputOf(root, root), 'prefix', configuration), destination: posix.join(owner.root, at) }))),
            ),
        );
        const installs = Record.fromEntries(
            yield* Effect.forEach(
                Record.toEntries(Array.groupBy(prefixes, Struct.get('root'))),
                Effect.fnUntraced(function* ([root, rows]) {
                    const { CMakeTree } = yield* Effect.promise(() => import('@rasm/nx-cpp/cmake-tree'));
                    const tree = NxWorkspace.ancestorsOrSelf(root).find((at) => existsSync(join(workspaceRoot, at, 'CMakePresets.json'))) ?? root;
                    const presets = yield* new CMakeTree({ workspaceRoot, tree }).presets;
                    const targets = yield* Effect.forEach(
                        Record.toEntries(Array.groupBy(rows, Struct.get('target'))),
                        Effect.fnUntraced(function* ([name, held]) {
                            const [{ configuration, release, folder }] = held;
                            const hosts = Array.dedupe(held.map(({ loader }) => loader.file)).toSorted();
                            const digests = Array.dedupe(held.flatMap(({ loader }) => loaded(loader)).map(Struct.get('digest'))).toSorted();
                            const sources = (yield* presets.ports(configuration)).sources.filter(NxWorkspace.isContained);
                            const row: Plugin['TargetRow'] = {
                                name,
                                target: {
                                    executor: executor('unreal'),
                                    cache: true,
                                    parallelism: false,
                                    options: { descriptor: hosts[0], hosts, prefix: { tree, configuration, folder } },
                                    inputs: [input(root), `^${input(root)}`, ...sources.map((at) => NxWorkspace.fileset(at)), ...digests.map((digest) => ({ runtime: `echo ${digest}` }))],
                                    outputs: [NxWorkspace.fileset(folder, release)],
                                    metadata: { description: `Installs ${root} into a prefix through CMake preset ${configuration} for Unreal Engine ${release}` },
                                },
                            };
                            return { row, sources };
                        }),
                    );
                    return [root, { targets: targets.map(Struct.get('row')), sources: [...presets.tracked, ...targets.flatMap(Struct.get('sources'))] }] as const;
                }),
                { concurrency: 'unbounded' },
            ),
        );
        return (file: string) =>
            Array.findFirst(descriptors, (descriptor) => descriptor.file === file).pipe(
                Option.match({
                    onNone: () => ({ projects: {}, sources: [escapeGlob(file)] }),
                    onSome: (descriptor) => {
                        const { root, name, manifest } = descriptor;
                        const base = posix.basename(file);
                        const unreal = executor('unreal');
                        const build = targetName('build');
                        const install = targetName('install');
                        const supported = Struct.keys(Engine.hosts);
                        const dependencies = uses.filter(({ user }) => user === descriptor);
                        const loaders = loadersOf(descriptor);
                        const hosts = Descriptor.$match(descriptor, { Project: (project) => [project], Plugin: () => uses.filter(({ used, contained }) => used === descriptor && contained).map(Struct.get('user')) });
                        const users = loaders.filter((loader) => !hosts.includes(loader));
                        const enabled = Array.dedupe(dependencies.flatMap(({ contained, used }) => (contained ? [] : [used.name]))).toSorted();
                        const builds = Array.match(Array.dedupe(hosts.map(Struct.get('name'))).toSorted(), { onEmpty: () => [], onNonEmpty: (projects) => [{ projects, target: build }] });
                        const digests = Array.dedupe(loaders.flatMap(loaded).map(Struct.get('digest'))).toSorted();
                        const engines = Array.dedupe([...loaders.flatMap(releases), ...majorMinor(manifest.EngineVersion)]).toSorted();
                        const output = outputOf(root, name);
                        const owners = Descriptor.$match(descriptor, { Project: () => dependencies.filter(Struct.get('contained')).map(Struct.get('used')), Plugin: (own) => [own] });
                        const staged = prefixes.filter(({ owner, loader }) => owners.includes(owner) && loaders.includes(loader));
                        const roots = Array.dedupe(Record.values(manifest.nx.packages).map(Struct.get('root'))).toSorted();
                        const native = Struct.pick(installs, roots);
                        const producers = staged.filter(({ loader }) => loaded(loader).length > 0).map((prefix) => ({ projects: [NxWorkspace.projectAt(prefix.root)], target: prefix.target }));
                        const packages = Record.fromIterableWith(staged, ({ destination, folder }) => [destination, folder]);
                        const packaged = Record.keys(manifest.nx.packages).map((at) => ({ dependentTasksOutputFiles: posix.join('**', at, '**', '*') }));
                        const sourceInput = input(root);
                        const released = String.isNonEmpty(manifest.VersionName ?? '') && digests.length > 0;
                        const nested = nestedByRoot[root];
                        const inputs = [sourceInput, `^${sourceInput}`, platformInput, ...(nested?.roots.map((at) => ({ input: input(at), projects: readProjectName(at) })) ?? [])];
                        const prerequisites = [...(enabled.length > 0 ? [{ projects: enabled, target: install }] : []), ...producers];
                        const compiled = { cache: true, weight: cores, inputs: [...inputs, ...(producers.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : [])], ...(prerequisites.length > 0 && { dependsOn: prerequisites }) };
                        const checked = { cache: true, inputs: [...inputs, ...packaged], dependsOn: [build] };
                        const editor = { descriptor: file, hosts: loaders.map(Struct.get('file')), ...(digests.length > 0 && { engineIdentity: digests.join(':') }) };
                        const compiling = { ...editor, ...(staged.length > 0 && { packages }) };
                        const packaging = { ...editor, dependencies: Array.dedupe(dependencies.filter(({ referenced }) => referenced).map(({ used }) => used.file)).toSorted() };
                        const row = (verb: string, description: string, target: TargetConfiguration) => ({ verb, target: { executor: unreal, parallelism: false, ...target, metadata: { description } } });
                        const facts = Descriptor.$match(descriptor, {
                            Project: () => ({
                                platforms: supported,
                                hostTypes: Array.empty<string>(),
                                edges: Array.empty<RawProjectGraphDependency>(),
                                sources: [escapeGlob(file), pluginGlob],
                                listings: [pluginGlob],
                                targets: [
                                    row('build', `Runs build of ${base} through UnrealBuildTool`, {
                                        ...compiled,
                                        outputs: [
                                            NxWorkspace.fileset(root, 'Binaries'),
                                            ...folders(manifest)
                                                .map((folder) => posix.join(root, folder))
                                                .filter(NxWorkspace.isContained)
                                                .map((folder) => NxWorkspace.fileset(folder, '**', 'Binaries')),
                                        ],
                                        options: { ...compiling, arguments: ['Development'] },
                                    }),
                                    row('configure', `Runs configure of ${base} through UnrealBuildTool -Mode=GenerateClangDatabase`, {
                                        ...compiled,
                                        outputs: Array.dedupe([
                                            NxWorkspace.fileset(root, 'compile_commands.json'),
                                            ...folders(manifest)
                                                .filter(Predicate.not(NxWorkspace.isContained))
                                                .map((folder) => posix.join(root, folder))
                                                .filter(NxWorkspace.isContained)
                                                .map((folder) => NxWorkspace.fileset(folder, 'compile_commands.json')),
                                        ]),
                                        options: { ...compiling, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: folders(manifest) },
                                    }),
                                    row('check', `Runs check of ${base} through UnrealBuildTool -StaticAnalyzer=Default`, { ...compiled, options: { ...compiling, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] } }),
                                ],
                            }),
                            Plugin: () => ({
                                platforms: Array.match(manifest.Modules, { onEmpty: () => supported, onNonEmpty: (modules) => Array.dedupe(modules.flatMap(({ PlatformAllowList, PlatformDenyList }) => Engine.platforms(PlatformAllowList, PlatformDenyList))).toSorted() }),
                                hostTypes: Array.dedupe(manifest.Modules.flatMap(({ Type }) => Array.fromNullishOr(Type))).toSorted(),
                                edges: roots.map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                sources: Array.dedupe([descriptorGlob, ...(nested?.manifests.map(escapeGlob) ?? []), ...roots.flatMap((at) => NxWorkspace.ancestorsOrSelf(at).map((folder) => escapeGlob(posix.join(folder, 'CMakePresets.json')))), ...Record.values(native).flatMap(Struct.get('sources')).map(escapeGlob)]),
                                listings: nested === undefined ? [] : [nested.pattern],
                                targets: [
                                    row('build', `Runs build of ${base} through AutomationTool BuildPlugin -StrictIncludes`, {
                                        ...compiled,
                                        outputs: [
                                            NxWorkspace.fileset(output, 'package'),
                                            ...Record.keys(manifest.nx.packages)
                                                .toSorted()
                                                .map((folder) => NxWorkspace.fileset(posix.join(root, folder), '*')),
                                        ],
                                        options: { ...compiling, ...packaging, package: { folder: posix.join(output, 'package'), log: posix.join(output, 'log') } },
                                    }),
                                    row('check', `Checks ${base} through ${build} and Fab store rules`, { ...checked, options: { ...packaging, builds: posix.join(output, 'package'), checkFab: true } }),
                                    row('test', `Runs test of ${base} through UnrealEditor-Cmd Automation RunTests`, {
                                        ...compiled,
                                        inputs: [...compiled.inputs, ...loaders.map((loader) => ({ input: input(loader.root), projects: loader.name }))],
                                        dependsOn: [install, ...producers],
                                        outputs: [NxWorkspace.fileset(output, 'report')],
                                        options: { ...compiling, arguments: ['Development'], report: posix.join(output, 'report') },
                                    }),
                                    {
                                        ...row('pack', `Runs pack of ${base} through Fab store checks and per-engine zip archives`, { ...checked, outputs: [NxWorkspace.fileset(output, 'archive')], options: { ...packaging, builds: posix.join(output, 'package'), archive: posix.join(output, 'archive') } }),
                                        release: released,
                                    },
                                    Array.match(users, {
                                        onEmpty: () => ({ verb: 'install', target: { executor: 'nx:noop', dependsOn: builds, inputs: [], metadata: { description: `Builds ${builds.flatMap(Struct.get('projects')).join(', ')}, where ${base} loads` } } }),
                                        onNonEmpty: () =>
                                            row('install', `Installs ${base} into the Plugins folder of each enabling Unreal project`, {
                                                dependsOn: [build, ...builds],
                                                inputs: [{ dependentTasksOutputFiles: '**/*' }],
                                                options: { descriptor: file, hosts: editor.hosts, users: users.map(Struct.get('file')), builds: posix.join(output, 'package') },
                                            }),
                                    }),
                                ],
                            }),
                        });
                        const implicitDependencies = Array.dedupe(dependencies.map(({ used }) => used.name)).toSorted();
                        return {
                            projects: {
                                ...Record.map(native, ({ targets }) => ({ targets })),
                                [root]: {
                                    name,
                                    metadata: { platforms: facts.platforms, ...(engines.length > 0 && { engines }), ...(facts.hostTypes.length > 0 && { hostTypes: facts.hostTypes }) },
                                    ...(implicitDependencies.length > 0 && { implicitDependencies }),
                                    ...(released && Descriptor.$is('Plugin')(descriptor) && { release: { version: { versionActionsOptions: { manifest: base } } } }),
                                    ...(Array.isReadonlyArrayNonEmpty(loaders) && { targets: facts.targets }),
                                },
                            },
                            sources: facts.sources,
                            listings: facts.listings,
                            installed: Array.dedupe([...loaders, ...prefixes.filter((prefix) => roots.includes(prefix.root)).map(Struct.get('loader'))].flatMap(({ probe }) => probe.stampFiles)).toSorted(),
                            environment: Engine.environment,
                            edges: facts.edges,
                        };
                    },
                }),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
