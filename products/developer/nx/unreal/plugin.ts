import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Data, Effect, FileSystem, Graph, Option, Order, Record, Schema, String, Struct } from 'effect';
import { Engine } from '#/engine';
import { Manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Descriptor = Data.TaggedEnum<{
    Project: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest; readonly engine: Option.Option<Engine>; readonly stampFiles: readonly string[] };
    Plugin: { readonly file: string; readonly root: string; readonly name: string; readonly manifest: Manifest };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DESCRIPTOR_GLOB = '**/*.{uproject,uplugin}';

// --- [MODELS] --------------------------------------------------------------------------

const Descriptor = Data.taggedEnum<Descriptor>();

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}/Saved'))),
        ...Struct.Record(['buildTargetName', 'typegenTargetName', 'checkTargetName', 'testTargetName', 'packTargetName', 'installTargetName', 'cleanTargetName', 'attachTargetName'], Schema.optionalKey(Schema.NonEmptyString)),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const folders = ({ AdditionalPluginDirectories }: Manifest) => ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)];

const majorMinor = (version: string | undefined) => Array.fromNullishOr(/^(?:UE_)?(?<release>\d+\.\d+)/u.exec(version?.trim() ?? '')?.groups?.['release']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: DESCRIPTOR_GLOB,
    options: Options,
    technology: 'unreal',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (_missed, { workspaceRoot, configFiles, options, executor, targetName, input, resolveOutput, platformInput }) {
        const read = yield* Effect.forEach(
            Array.sort(configFiles, Order.String),
            Effect.fnUntraced(function* (file) {
                const manifest = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file))).pipe(Effect.flatMap((text) => Manifest.read(text, file)));
                const located = { file, root: posix.dirname(file), name: posix.parse(file).name, manifest };
                return posix.extname(file) === '.uproject' ? Descriptor.Project({ ...located, ...(yield* Engine.probe(join(workspaceRoot, file), manifest.EngineAssociation)) }) : Descriptor.Plugin(located);
            }),
            { concurrency: 'unbounded' },
        );
        const descriptors = read.filter(({ manifest }) => !manifest.Installed);
        const indexed = descriptors.map((descriptor, index) => ({ descriptor, index }));
        const uses = Array.cartesianWith(
            indexed.filter(({ descriptor }) => Descriptor.$is('Plugin')(descriptor)),
            indexed,
            (used, user) => ({
                used: used.descriptor,
                user: user.descriptor,
                source: used.index,
                target: user.index,
                contained:
                    Descriptor.$is('Project')(user.descriptor) &&
                    folders(user.descriptor.manifest).some((folder) => paths.isContained(posix.relative(posix.join(user.descriptor.root, folder), used.descriptor.root))) &&
                    !user.descriptor.manifest.Plugins.some(({ name, enabled }) => !enabled && name === used.descriptor.name),
                referenced: used.index !== user.index && user.descriptor.manifest.Plugins.some(({ name, enabled }) => enabled && name === used.descriptor.name),
            }),
        ).filter(({ contained, referenced }) => contained || referenced);
        const graph = Graph.fromSnapshot({ type: 'directed', nodes: descriptors.map((data, index) => ({ index, data })), edges: uses.map(({ source, target }, index) => ({ index, source, target, data: undefined })) });
        return (file: string) =>
            Option.match(
                graph.pipe(
                    Graph.findNode((descriptor) => descriptor.file === file),
                    Option.flatMap((index) =>
                        graph.pipe(
                            Graph.getNode(index),
                            Option.map((descriptor) => ({ descriptor, index })),
                        ),
                    ),
                ),
                {
                    onNone: () => ({ projects: {}, sources: [escapeGlob(file)] }),
                    onSome: ({ descriptor, index }) => {
                        const { root, name, manifest } = descriptor;
                        const base = posix.basename(file);
                        const [unreal, build, install] = [executor('unreal'), targetName('build'), targetName('install')];
                        const supported = Struct.keys(Engine.hosts);
                        const dependencies = uses.filter(({ user }) => user === descriptor);
                        const loaders = Array.sortWith(graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter(Descriptor.$is('Project')), Struct.get('file'), Order.String);
                        const hosts = Descriptor.$match(descriptor, {
                            Project: (project) => [project],
                            Plugin: () => Array.sortWith(uses.filter(({ used, contained }) => used === descriptor && contained).map(Struct.get('user')), Struct.get('file'), Order.String),
                        });
                        const users = loaders.filter((loader) => !hosts.includes(loader));
                        const installs = Array.dedupe(dependencies.filter(({ contained }) => !contained).map(({ used }) => used.name)).toSorted();
                        const builds = [Array.dedupe(hosts.map(Struct.get('name'))).toSorted()].filter(Array.isArrayNonEmpty).map((projects) => ({ projects, target: build }));
                        const digests = Array.dedupe(loaders.flatMap(({ engine }) => engine.pipe(Option.map(Struct.get('digest')), Option.toArray))).toSorted();
                        const engines = Array.dedupe([...loaders.flatMap(({ engine, manifest: loaded }) => Option.match(engine, { onSome: ({ version }) => [version], onNone: () => majorMinor(loaded.EngineAssociation) })), ...majorMinor(manifest.EngineVersion)]).toSorted();
                        const resolved = resolveOutput(options.outputPath, root, name);
                        const output = resolved === '.' ? posix.join(root, 'Saved') : resolved;
                        const sourceInput = input(root);
                        const released = String.isNonEmpty(manifest.VersionName ?? '');
                        const inputs = [sourceInput, `^${sourceInput}`, platformInput, ...Descriptor.$match(descriptor, { Project: () => [], Plugin: () => [posix.join('{workspaceRoot}', escapeGlob(root), '**/*')] })];
                        const cached = { cache: true, inputs, ...(installs.length > 0 && { dependsOn: [{ projects: installs, target: install }] }) };
                        const editor = { descriptor: file, hosts: loaders.map(Struct.get('file')), ...(digests.length > 0 && { engineIdentity: digests.join(':') }) };
                        const packaging = { ...editor, dependencies: Array.dedupe(dependencies.filter(({ referenced }) => referenced).map(({ used }) => used.file)).toSorted() };
                        const row = (verb: string, target: TargetConfiguration, release = false) => ({ verb, ...(release && { release }), target: { executor: unreal, parallelism: false, ...target } });
                        const facts = Descriptor.$match(descriptor, {
                            Project: () => ({
                                platforms: supported,
                                hostTypes: Array.empty<string>(),
                                edges: [],
                                targets: [
                                    row('build', {
                                        ...cached,
                                        outputs: [
                                            posix.join(root, 'Binaries'),
                                            ...folders(manifest)
                                                .map((folder) => posix.join(root, folder))
                                                .filter(paths.isContained)
                                                .map((folder) => posix.join(escapeGlob(folder), '**', 'Binaries')),
                                        ].map((folder) => posix.join('{workspaceRoot}', folder)),
                                        options: { ...editor, arguments: ['Development'] },
                                        metadata: { description: `Runs build of ${base} through UnrealBuildTool` },
                                    }),
                                    row('typegen', {
                                        inputs: ['default', '^default'],
                                        options: { descriptor: file, hosts: editor.hosts, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: folders(manifest) },
                                        metadata: { description: `Runs typegen of ${base} through UnrealBuildTool -Mode=GenerateClangDatabase` },
                                    }),
                                    row('check', {
                                        ...cached,
                                        options: { ...editor, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] },
                                        metadata: { description: `Runs check of ${base} through UnrealBuildTool -StaticAnalyzer=Default` },
                                    }),
                                ],
                            }),
                            Plugin: () => ({
                                platforms: Array.match(manifest.Modules, {
                                    onEmpty: () => supported,
                                    onNonEmpty: (modules) =>
                                        Array.dedupe(
                                            modules.flatMap(({ PlatformAllowList, PlatformDenyList }) =>
                                                Array.difference(
                                                    Option.fromUndefinedOr(PlatformAllowList).pipe(
                                                        Option.map(Engine.platforms),
                                                        Option.getOrElse(() => supported),
                                                    ),
                                                    Engine.platforms(PlatformDenyList ?? []),
                                                ),
                                            ),
                                        ).toSorted(),
                                }),
                                hostTypes: Array.dedupe(manifest.Modules.flatMap(({ Type }) => Array.fromNullishOr(Type))).toSorted(),
                                edges: Array.dedupe(Record.values(manifest.nx.packages).map(Struct.get('project')))
                                    .toSorted()
                                    .map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                targets: [
                                    row('build', {
                                        ...cached,
                                        outputs: [
                                            posix.join('{workspaceRoot}', output, 'package'),
                                            ...Record.keys(manifest.nx.packages)
                                                .toSorted()
                                                .map((folder) => posix.join('{workspaceRoot}', escapeGlob(posix.join(root, normalizePath(folder))), '*')),
                                        ],
                                        options: { ...packaging, package: posix.join(output, 'package') },
                                        metadata: { description: `Runs build of ${base} through AutomationTool BuildPlugin -StrictIncludes` },
                                    }),
                                    row('check', {
                                        ...cached,
                                        dependsOn: [build],
                                        options: { ...packaging, builds: posix.join(output, 'package'), checkFab: true },
                                        metadata: { description: `Checks ${base} through ${build} and Fab store rules` },
                                    }),
                                    row('test', {
                                        ...cached,
                                        inputs: [...inputs, ...loaders.map((loader) => ({ input: input(loader.root), projects: loader.name }))],
                                        dependsOn: [install],
                                        outputs: [posix.join('{workspaceRoot}', output, 'report')],
                                        options: { ...editor, arguments: ['Development'], report: posix.join(output, 'report') },
                                        metadata: { description: `Runs test of ${base} through UnrealEditor-Cmd Automation RunTests` },
                                    }),
                                    row(
                                        'pack',
                                        {
                                            ...cached,
                                            dependsOn: [build],
                                            outputs: [posix.join('{workspaceRoot}', output, 'archive')],
                                            options: { ...packaging, builds: posix.join(output, 'package'), archive: posix.join(output, 'archive') },
                                            metadata: { description: `Runs pack of ${base} through Fab store checks and per-engine zip archives` },
                                        },
                                        released,
                                    ),
                                    Array.match(users, {
                                        onEmpty: () => ({ verb: 'install', target: { executor: 'nx:noop', dependsOn: builds, inputs: ['default', '^default'], metadata: { description: `Builds ${builds.flatMap(Struct.get('projects')).join(', ')}, where ${base} loads` } } }),
                                        onNonEmpty: () =>
                                            row('install', {
                                                dependsOn: [build, ...builds],
                                                inputs: ['default', '^default'],
                                                options: { descriptor: file, hosts: editor.hosts, users: users.map(Struct.get('file')), builds: posix.join(output, 'package') },
                                                metadata: { description: `Installs ${base} into the Plugins folder of each enabling Unreal project` },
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
                                    targets: Array.match(loaders, { onEmpty: () => [], onNonEmpty: () => facts.targets }),
                                },
                            },
                            sources: [DESCRIPTOR_GLOB],
                            installed: Array.dedupe(loaders.flatMap(Struct.get('stampFiles'))).toSorted(),
                            environment: Engine.environment,
                            edges: facts.edges,
                        };
                    },
                },
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
