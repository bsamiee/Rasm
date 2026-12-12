import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Data, Effect, FileSystem, Graph, Option, Order, Record, Schema, String, Struct } from 'effect';
import type { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Descriptor = Data.TaggedEnum<{
    Project: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest };
    Plugin: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DESCRIPTOR_GLOB = '**/*.{uproject,uplugin}';

// --- [MODELS] --------------------------------------------------------------------------

const Descriptor = Data.taggedEnum<Descriptor>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const folders = ({ AdditionalPluginDirectories }: Manifest) => ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)];

const majorMinor = (version: string | undefined) => Array.fromNullishOr(/^(?:UE_)?(?<release>\d+\.\d+)/u.exec(version?.trim() ?? '')?.groups?.['release']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: DESCRIPTOR_GLOB,
    options: Schema.Struct({ outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}/Saved'))) }),
    technology: 'unreal',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (missed, { workspaceRoot, configFiles, options, executor, targetName, input, resolveOutput, platformInput }) {
        if (Array.isReadonlyArrayEmpty(missed)) {
            return () => undefined;
        }
        const { Engine } = yield* Effect.promise(() => import('#/engine'));
        const read = yield* Effect.forEach(
            Array.sort(configFiles, Order.String),
            Effect.fnUntraced(function* (file) {
                const manifest = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file))).pipe(Effect.flatMap((text) => Manifest.read(text, file)));
                const located = { file, root: posix.dirname(file), name: posix.parse(file).name, manifest };
                return posix.extname(file) === '.uproject' ? Descriptor.Project(located) : Descriptor.Plugin(located);
            }),
            { concurrency: 'unbounded' },
        );
        const descriptors = read.filter(({ manifest }) => !manifest.Installed);
        const uses = Array.cartesianWith(descriptors.filter(Descriptor.$is('Plugin')), descriptors, (used, user) => ({
            used,
            user,
            contained: Descriptor.$is('Project')(user) && folders(user.manifest).some((folder) => NxWorkspace.isContained(posix.relative(posix.join(user.root, folder), used.root))) && !user.manifest.Plugins.some(({ name, enabled }) => !enabled && name === used.name),
            referenced: used !== user && user.manifest.Plugins.some(({ name, enabled }) => enabled && name === used.name),
        })).filter(({ contained, referenced }) => contained || referenced);
        const graph = Graph.fromSnapshot({ type: 'directed', nodes: descriptors.map((data, index) => ({ index, data })), edges: uses.map(({ used, user }, index) => ({ index, source: descriptors.indexOf(used), target: descriptors.indexOf(user), data: undefined })) });
        const missedSet = new Set(missed);
        const missedIndices = descriptors.flatMap((descriptor, index) => (missedSet.has(descriptor.file) ? [index] : []));
        const reachableProjects = graph.pipe(Graph.dfs({ start: missedIndices }), Graph.values, Array.fromIterable, Array.filter(Descriptor.$is('Project')), Array.dedupe);
        const probed = new Map(yield* Effect.forEach(reachableProjects, (project) => Effect.map(Engine.probe(join(workspaceRoot, project.file), project.manifest.EngineAssociation), (result) => [project.file, result] as const), { concurrency: 'unbounded' }));
        return (file: string) =>
            Array.findFirstWithIndex(descriptors, (descriptor) => descriptor.file === file).pipe(
                Option.match({
                    onNone: () => ({ projects: {}, sources: [escapeGlob(file)] }),
                    onSome: ([descriptor, index]) => {
                        const { root, name, manifest } = descriptor;
                        const base = posix.basename(file);
                        const unreal = executor('unreal');
                        const build = targetName('build');
                        const install = targetName('install');
                        const supported = Struct.keys(Engine.hosts);
                        const dependencies = uses.filter(({ user }) => user === descriptor);
                        const loaders = Array.sortWith(graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter(Descriptor.$is('Project')), Struct.get('file'), Order.String);
                        const hosts = Descriptor.$match(descriptor, { Project: (project) => [project], Plugin: () => uses.filter(({ used, contained }) => used === descriptor && contained).map(Struct.get('user')) });
                        const users = loaders.filter((loader) => !hosts.includes(loader));
                        const installs = Array.dedupe(dependencies.filter(({ contained }) => !contained).map(({ used }) => used.name)).toSorted();
                        const builds = [Array.dedupe(hosts.map(Struct.get('name'))).toSorted()].filter(Array.isArrayNonEmpty).map((projects) => ({ projects, target: build }));
                        const probeOf = (loader: { readonly file: string }) => probed.get(loader.file) ?? { engine: Option.none<Engine>(), stampFiles: Array.empty<string>() };
                        const digests = Array.dedupe(loaders.flatMap((loader) => probeOf(loader).engine.pipe(Option.map(Struct.get('digest')), Option.toArray))).toSorted();
                        const engines = Array.dedupe([...loaders.flatMap((loader) => Option.match(probeOf(loader).engine, { onSome: ({ version }) => [version], onNone: () => majorMinor(loader.manifest.EngineAssociation) })), ...majorMinor(manifest.EngineVersion)]).toSorted();
                        const resolved = resolveOutput(options.outputPath, root, name);
                        const output = resolved === '.' ? posix.join(root, 'Saved') : resolved;
                        const sourceInput = input(root);
                        const released = String.isNonEmpty(manifest.VersionName ?? '');
                        const inputs = [sourceInput, `^${sourceInput}`, platformInput, ...Descriptor.$match(descriptor, { Project: () => [], Plugin: () => [NxWorkspace.fileset(root, '**/*')] })];
                        const cached = { cache: true, inputs, ...(installs.length > 0 && { dependsOn: [{ projects: installs, target: install }] }) };
                        const editor = { descriptor: file, hosts: loaders.map(Struct.get('file')), ...(digests.length > 0 && { engineIdentity: digests.join(':') }) };
                        const packaging = { ...editor, dependencies: Array.dedupe(dependencies.filter(({ referenced }) => referenced).map(({ used }) => used.file)).toSorted() };
                        const row = (verb: string, description: string, target: TargetConfiguration) => ({ verb, target: { executor: unreal, parallelism: false, ...target, metadata: { description } } });
                        const facts = Descriptor.$match(descriptor, {
                            Project: () => ({
                                platforms: supported,
                                hostTypes: Array.empty<string>(),
                                edges: [],
                                targets: [
                                    row('build', `Runs build of ${base} through UnrealBuildTool`, {
                                        ...cached,
                                        outputs: [
                                            NxWorkspace.fileset(root, 'Binaries'),
                                            ...folders(manifest)
                                                .map((folder) => posix.join(root, folder))
                                                .filter(NxWorkspace.isContained)
                                                .map((folder) => NxWorkspace.fileset(folder, '**', 'Binaries')),
                                        ],
                                        options: { ...editor, arguments: ['Development'] },
                                    }),
                                    row('typegen', `Runs typegen of ${base} through UnrealBuildTool -Mode=GenerateClangDatabase`, {
                                        inputs: ['default', '^default'],
                                        options: { descriptor: file, hosts: editor.hosts, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: folders(manifest) },
                                    }),
                                    row('check', `Runs check of ${base} through UnrealBuildTool -StaticAnalyzer=Default`, {
                                        ...cached,
                                        options: { ...editor, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] },
                                    }),
                                ],
                            }),
                            Plugin: () => ({
                                platforms: Array.match(manifest.Modules, {
                                    onEmpty: () => supported,
                                    onNonEmpty: (modules) => Array.dedupe(modules.flatMap(({ PlatformAllowList, PlatformDenyList }) => Engine.platforms(PlatformAllowList, PlatformDenyList))).toSorted(),
                                }),
                                hostTypes: Array.dedupe(manifest.Modules.flatMap(({ Type }) => Array.fromNullishOr(Type))).toSorted(),
                                edges: Array.dedupe(Record.values(manifest.nx.packages).map(Struct.get('project')))
                                    .toSorted()
                                    .map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                targets: [
                                    row('build', `Runs build of ${base} through AutomationTool BuildPlugin -StrictIncludes`, {
                                        ...cached,
                                        outputs: [
                                            NxWorkspace.fileset(output, 'package'),
                                            ...Record.keys(manifest.nx.packages)
                                                .toSorted()
                                                .map((folder) => NxWorkspace.fileset(posix.join(root, normalizePath(folder)), '*')),
                                        ],
                                        options: { ...packaging, package: posix.join(output, 'package') },
                                    }),
                                    row('check', `Checks ${base} through ${build} and Fab store rules`, {
                                        ...cached,
                                        dependsOn: [build],
                                        options: { ...packaging, builds: posix.join(output, 'package'), checkFab: true },
                                    }),
                                    row('test', `Runs test of ${base} through UnrealEditor-Cmd Automation RunTests`, {
                                        ...cached,
                                        inputs: [...inputs, ...loaders.map((loader) => ({ input: input(loader.root), projects: loader.name }))],
                                        dependsOn: [install],
                                        outputs: [NxWorkspace.fileset(output, 'report')],
                                        options: { ...editor, arguments: ['Development'], report: posix.join(output, 'report') },
                                    }),
                                    {
                                        ...row('pack', `Runs pack of ${base} through Fab store checks and per-engine zip archives`, {
                                            ...cached,
                                            dependsOn: [build],
                                            outputs: [NxWorkspace.fileset(output, 'archive')],
                                            options: { ...packaging, builds: posix.join(output, 'package'), archive: posix.join(output, 'archive') },
                                        }),
                                        release: released,
                                    },
                                    Array.match(users, {
                                        onEmpty: () => ({ verb: 'install', target: { executor: 'nx:noop', dependsOn: builds, inputs: ['default', '^default'], metadata: { description: `Builds ${builds.flatMap(Struct.get('projects')).join(', ')}, where ${base} loads` } } }),
                                        onNonEmpty: () =>
                                            row('install', `Installs ${base} into the Plugins folder of each enabling Unreal project`, {
                                                dependsOn: [build, ...builds],
                                                inputs: ['default', '^default'],
                                                options: { descriptor: file, hosts: editor.hosts, users: users.map(Struct.get('file')), builds: posix.join(output, 'package') },
                                            }),
                                    }),
                                ],
                            }),
                        });
                        const implicitDependencies = Array.dedupe(dependencies.map(({ used }) => used.name)).toSorted();
                        return {
                            projects: {
                                [root]: {
                                    name,
                                    metadata: { platforms: facts.platforms, ...(engines.length > 0 && { engines }), ...(facts.hostTypes.length > 0 && { hostTypes: facts.hostTypes }) },
                                    ...(implicitDependencies.length > 0 && { implicitDependencies }),
                                    ...(released && Descriptor.$is('Plugin')(descriptor) && { release: { version: { versionActionsOptions: { manifest: base } } } }),
                                    ...(Array.isReadonlyArrayNonEmpty(loaders) && { targets: facts.targets }),
                                },
                            },
                            sources: [DESCRIPTOR_GLOB],
                            installed: Array.dedupe(loaders.flatMap((loader) => probeOf(loader).stampFiles)).toSorted(),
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
