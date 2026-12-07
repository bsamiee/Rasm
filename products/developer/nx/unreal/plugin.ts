import { join, posix } from 'node:path';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Effect, FileSystem, Graph, Option, Order, Record, Result, Schema, String, Struct } from 'effect';
import { engine } from '#/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type UnrealPlatform = (typeof engine.platforms)[number];

interface ProjectItem {
    readonly kind: 'project';
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly engineAssociation: string;
    readonly folders: readonly string[];
    readonly references: typeof References.Type;
    readonly probe: Effect.Success<ReturnType<typeof engine.probe>>;
}

interface PluginItem {
    readonly kind: 'plugin';
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly version?: string;
    readonly engineVersion?: string;
    readonly references: typeof References.Type;
    readonly modules: readonly ModuleManifest[];
    readonly packages: (typeof PluginManifest.Type)['nx']['packages'];
}

type DescriptorItem = ProjectItem | PluginItem;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DESCRIPTOR_GLOB = '**/*.{uproject,uplugin}';
const UNREAL_PLATFORM_MAP: Readonly<Record<string, UnrealPlatform>> = { Mac: 'darwin', Linux: 'linux', LinuxArm64: 'linux' };
const PLATFORM_RUNTIME = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
    typegenTargetName: Schema.optionalKey(Schema.NonEmptyString),
    checkTargetName: Schema.optionalKey(Schema.NonEmptyString),
    testTargetName: Schema.optionalKey(Schema.NonEmptyString),
    packTargetName: Schema.optionalKey(Schema.NonEmptyString),
    installTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
    attachTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

const References = Schema.Array(
    Schema.Struct({
        name: Schema.String,
        enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' })),
).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));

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

const PluginManifest = Schema.fromJsonString(
    Schema.Struct({
        Version: Schema.Int.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        VersionName: Schema.optionalKey(Schema.String),
        EngineVersion: Schema.optionalKey(Schema.String),
        Installed: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        Plugins: References,
        Modules: Schema.Array(ModuleManifest).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        nx: Schema.Struct({
            packages: Schema.Record(
                Schema.String,
                Schema.Struct({
                    project: Schema.String,
                    target: Schema.optionalKey(Schema.String),
                    configuration: Schema.optionalKey(Schema.String),
                }),
            ),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeEngineVersion = (value: string): Option.Option<string> => {
    const match = /^(?:UE_)?(?<major>\d+)\.(?<minor>\d+)/u.exec(value.trim());
    return match?.groups?.['major'] !== undefined && match.groups['minor'] !== undefined ? Option.some(`${match.groups['major']}.${match.groups['minor']}`) : Option.none();
};

const mapUnrealPlatforms = (list: readonly string[]) => Array.dedupe(list.flatMap((entry) => Option.toArray(Record.get(UNREAL_PLATFORM_MAP, entry))));

const inferPlatforms = (item: DescriptorItem): readonly UnrealPlatform[] => {
    if (item.kind === 'project' || item.modules.length === 0 || !item.modules.some(({ PlatformAllowList, PlatformDenyList }) => PlatformAllowList !== undefined || PlatformDenyList !== undefined)) {
        return engine.platforms;
    }
    return Array.dedupe(
        item.modules.flatMap(({ PlatformAllowList, PlatformDenyList }) => {
            const allowed = PlatformAllowList === undefined ? engine.platforms : mapUnrealPlatforms(PlatformAllowList);
            const denied = PlatformDenyList === undefined ? Array.empty<UnrealPlatform>() : mapUnrealPlatforms(PlatformDenyList);
            return allowed.filter((each) => !denied.includes(each));
        }),
    ).toSorted();
};

const loadDescriptor = Effect.fnUntraced(function* (workspaceRoot: string, file: string, registry: Effect.Success<ReturnType<typeof engine.registry>>): Effect.fn.Return<Result.Result<DescriptorItem, void>, Error, FileSystem.FileSystem> {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* fs.readFileString(join(workspaceRoot, file));
    const root = posix.dirname(file);
    if (file.endsWith('.uproject')) {
        const { EngineAssociation, Plugins, AdditionalPluginDirectories } = yield* Schema.decodeEffect(ProjectManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
        return Result.succeed<DescriptorItem>({
            kind: 'project',
            file,
            root,
            name: posix.basename(file, '.uproject'),
            engineAssociation: EngineAssociation,
            folders: ['Plugins', ...AdditionalPluginDirectories.map(normalizePath)],
            references: Plugins,
            probe: yield* engine.probe(join(workspaceRoot, file), EngineAssociation, registry),
        });
    }
    const { VersionName, EngineVersion, Installed, Plugins, Modules, nx } = yield* Schema.decodeEffect(PluginManifest)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
    return Installed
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
          });
});

const prepareWorkspace = Effect.fnUntraced(function* ({ workspaceRoot, configFiles, isContained }: { readonly workspaceRoot: string; readonly configFiles: readonly string[]; readonly isContained: (relativePath: string) => boolean }) {
    const registry = yield* engine.registry();
    const items = yield* Effect.filterMapEffect(Array.sort(configFiles, Order.String), (file) => loadDescriptor(workspaceRoot, file, registry), { concurrency: 'unbounded' });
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
    nodes: (file, options, { executor, targetName, input, isContained, resolveOutput }, prepared) => {
        const entry = prepared.byFile.get(file);
        if (entry === undefined) {
            return { projects: {}, sources: [escapeGlob(file)] };
        }
        const { item, index } = entry;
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
        const rawTargets =
            item.kind === 'project'
                ? [
                      {
                          verb: 'build',
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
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
                          },
                      },
                      {
                          verb: 'typegen',
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
                              inputs: ['default', '^default'],
                              options: { descriptor: file, hosts: hostFiles, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: item.folders },
                              metadata: { description: `Runs typegen of ${manifest} through UnrealBuildTool -Mode=GenerateClangDatabase` },
                          },
                      },
                      {
                          verb: 'check',
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
                              ...cached,
                              options: { ...editor, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] },
                              metadata: { description: `Runs check of ${manifest} through UnrealBuildTool -StaticAnalyzer=Default` },
                          },
                      },
                  ]
                : [
                      {
                          verb: 'build',
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
                              ...cached,
                              outputs: [
                                  posix.join('{workspaceRoot}', resolvedOutput, 'package'),
                                  ...Record.keys(item.packages)
                                      .toSorted()
                                      .map((folder) => posix.join('{workspaceRoot}', escapeGlob(posix.join(root, normalizePath(folder))), '*')),
                              ],
                              options: { ...packaging, package: posix.join(resolvedOutput, 'package') },
                              metadata: { description: `Runs build of ${manifest} through AutomationTool BuildPlugin -StrictIncludes` },
                          },
                      },
                      {
                          verb: 'check',
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
                              ...cached,
                              dependsOn: [buildTarget],
                              options: { ...packaging, builds: posix.join(resolvedOutput, 'package'), checkFab: true },
                              metadata: { description: `Checks ${manifest} through ${buildTarget} and Fab store rules` },
                          },
                      },
                      {
                          verb: 'test',
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
                              ...cached,
                              inputs: [...baseInputs, ...loaders.map((other) => ({ input: input(other.root), projects: other.name }))],
                              dependsOn: [installTarget],
                              outputs: [posix.join('{workspaceRoot}', resolvedOutput, 'report')],
                              options: { ...editor, arguments: ['Development'], report: posix.join(resolvedOutput, 'report') },
                              metadata: { description: `Runs test of ${manifest} through UnrealEditor-Cmd Automation RunTests` },
                          },
                      },
                      {
                          verb: 'pack',
                          release: item.version !== undefined,
                          target: {
                              executor: unrealExecutor,
                              parallelism: false,
                              ...cached,
                              dependsOn: [buildTarget],
                              outputs: [posix.join('{workspaceRoot}', resolvedOutput, 'archive')],
                              options: { ...packaging, builds: posix.join(resolvedOutput, 'package'), archive: posix.join(resolvedOutput, 'archive') },
                              metadata: { description: `Runs pack of ${manifest} through Fab store checks and per-engine zip archives` },
                          },
                      },
                      users.length > 0
                          ? {
                                verb: 'install',
                                target: {
                                    executor: unrealExecutor,
                                    parallelism: false,
                                    dependsOn: [buildTarget, ...builds],
                                    inputs: ['default', '^default'],
                                    options: { descriptor: file, hosts: hostFiles, users: users.map(Struct.get('file')), builds: posix.join(resolvedOutput, 'package') },
                                    metadata: { description: `Installs ${manifest} into the Plugins folder of each enabling Unreal project` },
                                },
                            }
                          : {
                                verb: 'install',
                                target: {
                                    executor: 'nx:noop',
                                    dependsOn: builds,
                                    inputs: ['default', '^default'],
                                    metadata: { description: `Builds ${builds.flatMap(Struct.get('projects')).join(', ')}, where ${manifest} loads` },
                                },
                            },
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
