import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Effect, FileSystem, Graph, Option, Order, Record, Result, Schema, String, Struct } from 'effect';
import { engine } from '#/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type UnrealPlatform = 'darwin' | 'linux';

type ProbeResult = { readonly found: true; readonly version: string; readonly digest: string; readonly stampFiles: readonly string[] } | { readonly found: false; readonly stampFiles: readonly string[] };

interface ProjectItem {
    readonly kind: 'project';
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly engineAssociation: string;
    readonly folders: readonly string[];
    readonly references: readonly Reference[];
    readonly probe: ProbeResult;
}

interface PluginItem {
    readonly kind: 'plugin';
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly version?: string;
    readonly engineVersion?: string;
    readonly references: readonly Reference[];
    readonly modules: readonly ModuleManifest[];
    readonly packages: Record.ReadonlyRecord<string, PackageSpec>;
}

type DescriptorItem = ProjectItem | PluginItem;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DESCRIPTOR_GLOB = '**/*.{uproject,uplugin}';
const UNREAL_PLATFORM_MAP: Record.ReadonlyRecord<string, UnrealPlatform> = { Mac: 'darwin', Linux: 'linux', LinuxArm64: 'linux' };
const PLATFORM_RUNTIME = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath', 'buildTargetName', 'typegenTargetName', 'checkTargetName', 'testTargetName', 'packTargetName', 'installTargetName', 'cleanTargetName', 'attachTargetName'], Schema.optionalKey(Schema.NonEmptyString)))) {}

class Reference extends Schema.Opaque<Reference>()(
    Schema.Struct({
        name: Schema.String,
        enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' })),
) {}

const References = Schema.Array(Reference).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));

const ProjectManifest = Schema.fromJsonString(
    Schema.Struct({
        EngineAssociation: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))),
        Plugins: References,
        AdditionalPluginDirectories: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
);

class ModuleManifest extends Schema.Opaque<ModuleManifest>()(
    Schema.Struct({
        Name: Schema.String,
        Type: Schema.optionalKey(Schema.String),
        PlatformAllowList: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        PlatformDenyList: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

class PackageSpec extends Schema.Opaque<PackageSpec>()(
    Schema.Struct({
        project: Schema.String,
        target: Schema.optionalKey(Schema.String),
        configuration: Schema.optionalKey(Schema.String),
    }),
) {}

const PluginManifest = Schema.fromJsonString(
    Schema.Struct({
        Version: Schema.Int.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        VersionName: Schema.optionalKey(Schema.String),
        EngineVersion: Schema.optionalKey(Schema.String),
        Installed: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        Plugins: References,
        Modules: Schema.Array(ModuleManifest).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        nx: Schema.Struct({
            packages: Schema.Record(Schema.String, PackageSpec),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeEngineVersion = (value: string): Option.Option<string> => {
    const match = /^(?:UE_)?(?<major>\d+)\.(?<minor>\d+)/u.exec(value.trim());
    return match?.groups?.['major'] !== undefined && match.groups['minor'] !== undefined ? Option.some(`${match.groups['major']}.${match.groups['minor']}`) : Option.none();
};

const mapUnrealPlatforms = (list: readonly string[]) => Array.dedupe(list.flatMap((entry) => Option.toArray(Record.get(UNREAL_PLATFORM_MAP, entry))));

const inferPlatforms = (item: DescriptorItem): readonly UnrealPlatform[] =>
    item.kind === 'project' || item.modules.length === 0 || !item.modules.some(({ PlatformAllowList, PlatformDenyList }) => PlatformAllowList !== undefined || PlatformDenyList !== undefined)
        ? engine.platforms
        : Array.dedupe(
              item.modules.flatMap(({ PlatformAllowList, PlatformDenyList }) => {
                  const allowed = PlatformAllowList === undefined ? engine.platforms : mapUnrealPlatforms(PlatformAllowList);
                  const denied = PlatformDenyList === undefined ? [] : mapUnrealPlatforms(PlatformDenyList);
                  return allowed.filter((each) => !denied.includes(each));
              }),
          ).toSorted();

const decodePluginDescriptor = (file: string, root: string, text: string) =>
    Schema.decodeEffect(PluginManifest)(text).pipe(
        Effect.mapBoth({
            onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
            onSuccess: ({ VersionName, EngineVersion, Installed, Plugins, Modules, nx }): Result.Result<DescriptorItem, void> =>
                Installed
                    ? Result.failVoid
                    : Result.succeed<DescriptorItem>({
                          kind: 'plugin',
                          file,
                          root,
                          name: posix.basename(file, '.uplugin'),
                          ...(VersionName !== undefined && String.isNonEmpty(VersionName) && { version: VersionName }),
                          ...(EngineVersion !== undefined && { engineVersion: EngineVersion }),
                          references: Plugins,
                          modules: Modules,
                          packages: nx.packages,
                      }),
        }),
    );

const decodeProjectDescriptor = Effect.fnUntraced(function* (file: string, root: string, text: string, probe: (association: string) => Effect.Effect<ProbeResult, Error, FileSystem.FileSystem>) {
    const { EngineAssociation, Plugins, AdditionalPluginDirectories } = yield* Schema.decodeEffect(ProjectManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
    return Result.succeed<DescriptorItem>({
        kind: 'project',
        file,
        root,
        name: posix.basename(file, '.uproject'),
        engineAssociation: EngineAssociation,
        folders: ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)],
        references: Plugins,
        probe: yield* probe(EngineAssociation),
    });
});

const prepareWorkspace = Effect.fnUntraced(function* ({ workspaceRoot, configFiles, isContained }: createPlugin<Options>) {
    const fs = yield* FileSystem.FileSystem;
    const registry = yield* engine.registry();
    const items = yield* Effect.filterMapEffect(
        Array.sort(configFiles, Order.String),
        Effect.fnUntraced(function* (file) {
            const text = yield* fs.readFileString(join(workspaceRoot, file));
            const root = posix.dirname(file);
            return file.endsWith('.uproject') ? yield* decodeProjectDescriptor(file, root, text, (association) => engine.probe(join(workspaceRoot, file), association, registry)) : yield* decodePluginDescriptor(file, root, text);
        }),
        { concurrency: 'unbounded' },
    );
    const indexed = items.map((item, index) => ({ item, index }));
    const uses = Array.cartesianWith(
        indexed.filter((entry): entry is { readonly item: PluginItem; readonly index: number } => entry.item.kind === 'plugin'),
        indexed,
        (pluginEntry, userEntry) => ({
            plugin: pluginEntry.item,
            pluginIndex: pluginEntry.index,
            user: userEntry.item,
            userIndex: userEntry.index,
            contained: userEntry.item.kind === 'project' && userEntry.item.folders.some((folder) => isContained(posix.relative(posix.join(userEntry.item.root, folder), pluginEntry.item.root))) && !userEntry.item.references.some(({ name, enabled }) => !enabled && name === pluginEntry.item.name),
            referenced: pluginEntry.item !== userEntry.item && userEntry.item.references.some(({ name, enabled }) => enabled && name === pluginEntry.item.name),
        }),
    ).filter(({ contained, referenced }) => contained || referenced);
    return {
        byFile: new Map(indexed.map((entry) => [entry.item.file, entry] as const)),
        uses,
        graph: Graph.fromSnapshot({
            type: 'directed',
            nodes: indexed.map(({ item: data, index }) => ({ index, data })),
            edges: uses.map(({ pluginIndex, userIndex }, index) => ({ index, source: pluginIndex, target: userIndex, data: undefined })),
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: DESCRIPTOR_GLOB,
    options: Options,
    technology: 'unreal',
    versionActions: true,
    dependencies: true,
    prepare: (_, __, context) => prepareWorkspace(context),
    nodes: (file, options, { executor, targetName, input, isContained, resolveOutput }, prepared) =>
        Option.match(Option.fromUndefinedOr(prepared.byFile.get(file)), {
            onNone: () => ({ projects: {}, sources: [escapeGlob(file)] }),
            onSome: ({ item, index }) => {
                const { root, name } = item;
                const manifest = posix.relative(root, file);
                const unrealExecutor = executor('unreal');
                const buildTarget = targetName('build');
                const installTarget = targetName('install');
                const dependencies = prepared.uses.filter(({ user }) => user === item);
                const loaders = Array.sortWith(
                    prepared.graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter((other): other is ProjectItem => other.kind === 'project'),
                    Struct.get('file'),
                    Order.String,
                );
                const hosts =
                    item.kind === 'project'
                        ? [item]
                        : Array.sortWith(
                              prepared.uses.filter(({ plugin: candidate, contained }) => candidate === item && contained).map(({ user }) => user),
                              Struct.get('file'),
                              Order.String,
                          );
                const hostSet = new Set(hosts);
                const users = loaders.filter((other) => !hostSet.has(other));
                const installs = Array.dedupe(dependencies.filter(({ contained }) => !contained).map(({ plugin: candidate }) => candidate.name)).toSorted();
                const builds = hosts.length > 0 ? [{ projects: Array.dedupe(hosts.map(Struct.get('name'))).toSorted(), target: buildTarget }] : [];
                const engineDigests = Array.dedupe(loaders.flatMap(({ probe }) => (probe.found ? [probe.digest] : []))).toSorted();
                const engines = Array.dedupe([
                    ...loaders.flatMap(({ probe, engineAssociation }) => (probe.found ? [probe.version] : Option.toArray(normalizeEngineVersion(engineAssociation)))),
                    ...(item.kind === 'plugin' && item.engineVersion !== undefined ? Option.toArray(normalizeEngineVersion(item.engineVersion)) : []),
                ]).toSorted();
                const hostTypes = item.kind === 'plugin' ? Array.dedupe(item.modules.flatMap(({ Type }) => Array.fromNullishOr(Type))).toSorted() : [];
                const rawOutput = resolveOutput(options.outputPath ?? '{projectRoot}/Saved', root, name);
                const resolvedOutput = rawOutput === '.' ? posix.join(root, 'Saved') : rawOutput;
                const sourceInput = input(root);
                const pluginFilesInput = root === '.' ? '{workspaceRoot}/**/*' : posix.join('{workspaceRoot}', escapeGlob(root), '**/*');
                const baseInputs: NonNullable<TargetConfiguration['inputs']> = [sourceInput, `^${sourceInput}`, PLATFORM_RUNTIME, ...(item.kind === 'plugin' ? [pluginFilesInput] : [])];
                const cached = { cache: true, inputs: baseInputs, ...(installs.length > 0 && { dependsOn: [{ projects: installs, target: installTarget }] }) };
                const hostFiles = loaders.map(Struct.get('file'));
                const editor = { descriptor: file, hosts: hostFiles, ...(engineDigests.length > 0 && { engineIdentity: engineDigests.join(':') }) };
                const packaging = { ...editor, dependencies: Array.dedupe(dependencies.filter(({ referenced }) => referenced).map(({ plugin: candidate }) => candidate.file)).toSorted() };
                const unrealRow = (verb: string, target: TargetConfiguration, release?: boolean) => ({
                    verb,
                    ...(release === true && { release: true }),
                    target: { executor: unrealExecutor, parallelism: false, ...target },
                });
                const pluginInstallTarget =
                    users.length > 0
                        ? unrealRow('install', {
                              dependsOn: [buildTarget, ...builds],
                              inputs: ['default', '^default'],
                              options: { descriptor: file, hosts: hostFiles, users: users.map(Struct.get('file')), builds: posix.join(resolvedOutput, 'package') },
                              metadata: { description: `Installs ${manifest} into the Plugins folder of each enabling Unreal project` },
                          })
                        : {
                              verb: 'install',
                              target: {
                                  executor: 'nx:noop',
                                  dependsOn: builds,
                                  inputs: ['default', '^default'],
                                  metadata: { description: `Builds ${builds.flatMap(Struct.get('projects')).join(', ')}, where ${manifest} loads` },
                              },
                          };
                const rawTargets =
                    item.kind === 'project'
                        ? [
                              unrealRow('build', {
                                  ...cached,
                                  outputs: [
                                      posix.join(root, 'Binaries'),
                                      ...item.folders
                                          .map((folder) => posix.join(root, folder))
                                          .filter(isContained)
                                          .map((folder) => posix.join(escapeGlob(folder), '**', 'Binaries')),
                                  ].map((output) => posix.join('{workspaceRoot}', output)),
                                  options: { ...editor, arguments: ['Development'] },
                                  metadata: { description: `Runs build of ${manifest} through UnrealBuildTool` },
                              }),
                              unrealRow('typegen', {
                                  inputs: ['default', '^default'],
                                  options: { descriptor: file, hosts: hostFiles, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: item.folders },
                                  metadata: { description: `Runs typegen of ${manifest} through UnrealBuildTool -Mode=GenerateClangDatabase` },
                              }),
                              unrealRow('check', {
                                  ...cached,
                                  options: { ...editor, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] },
                                  metadata: { description: `Runs check of ${manifest} through UnrealBuildTool -StaticAnalyzer=Default` },
                              }),
                          ]
                        : [
                              unrealRow('build', {
                                  ...cached,
                                  outputs: [
                                      posix.join('{workspaceRoot}', resolvedOutput, 'package'),
                                      ...Record.keys(item.packages)
                                          .toSorted()
                                          .map((folder) => posix.join('{workspaceRoot}', escapeGlob(posix.join(root, normalizePath(folder))), '*')),
                                  ],
                                  options: { ...packaging, package: posix.join(resolvedOutput, 'package') },
                                  metadata: { description: `Runs build of ${manifest} through AutomationTool BuildPlugin -StrictIncludes` },
                              }),
                              unrealRow('check', {
                                  ...cached,
                                  dependsOn: [buildTarget],
                                  options: { ...packaging, builds: posix.join(resolvedOutput, 'package'), checkFab: true },
                                  metadata: { description: `Checks ${manifest} through ${buildTarget} and Fab store rules` },
                              }),
                              unrealRow('test', {
                                  ...cached,
                                  inputs: [...baseInputs, ...loaders.map((other) => ({ input: input(other.root), projects: other.name }))],
                                  dependsOn: [installTarget],
                                  outputs: [posix.join('{workspaceRoot}', resolvedOutput, 'report')],
                                  options: { ...editor, arguments: ['Development'], report: posix.join(resolvedOutput, 'report') },
                                  metadata: { description: `Runs test of ${manifest} through UnrealEditor-Cmd Automation RunTests` },
                              }),
                              unrealRow(
                                  'pack',
                                  {
                                      ...cached,
                                      dependsOn: [buildTarget],
                                      outputs: [posix.join('{workspaceRoot}', resolvedOutput, 'archive')],
                                      options: { ...packaging, builds: posix.join(resolvedOutput, 'package'), archive: posix.join(resolvedOutput, 'archive') },
                                      metadata: { description: `Runs pack of ${manifest} through Fab store checks and per-engine zip archives` },
                                  },
                                  item.version !== undefined,
                              ),
                              pluginInstallTarget,
                          ];
                const targets = loaders.length === 0 ? [] : rawTargets;
                const implicitDependencies = Array.dedupe(dependencies.map(({ plugin: candidate }) => candidate.name)).toSorted();
                const edges: readonly RawProjectGraphDependency[] =
                    item.kind === 'plugin'
                        ? Array.dedupe(Record.values(item.packages).map(Struct.get('project')))
                              .toSorted()
                              .map((target) => ({ source: root, target, type: DependencyType.implicit }))
                        : [];
                return {
                    projects: {
                        [root]: {
                            name,
                            metadata: { platforms: inferPlatforms(item), ...(engines.length > 0 && { engines }), ...(hostTypes.length > 0 && { hostTypes }) },
                            ...(implicitDependencies.length > 0 && { implicitDependencies }),
                            ...(item.kind === 'plugin' && item.version !== undefined && { release: { version: { versionActionsOptions: { manifest } } } }),
                            targets,
                        },
                    },
                    sources: [DESCRIPTOR_GLOB],
                    installed: Array.dedupe(loaders.flatMap(({ probe }) => probe.stampFiles)).toSorted(),
                    environment: engine.environment,
                    edges,
                };
            },
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
