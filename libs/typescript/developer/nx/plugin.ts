import { existsSync, readdirSync, realpathSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import { basename, dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
    type CreateDependencies,
    type CreateDependenciesContext,
    type CreateNodes,
    type CreateNodesContext,
    type CreateNodesResult,
    type CreateNodesResultArray,
    escapeGlob,
    hashArray,
    normalizePath,
    type NxPlugin,
    type PostTasksExecution,
    type PreTasksExecution,
    type ProjectConfiguration,
    type ProjectGraphExternalNode,
    type RawProjectGraphDependency,
    readJsonFile,
    type TargetConfiguration,
} from '@nx/devkit';
import { emitPluginWorkerLog, getDaemonClientEnvGeneration, hashFile, hashObject, type PackageJson, PluginCache } from '@nx/devkit/internal';
import { Array, Cause, Effect, Filter, Formatter, Function, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import type { clean } from '#/executors/clean/executor';
import type { releasePublish } from '#/executors/release-publish/executor';
import type { upgrade } from '#/executors/upgrade/executor';
import type { Runtime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type TargetNames = Readonly<Partial<Record<`${string}TargetName`, string>>>;

type MaybeAsync<A> = A | Promise<A> | Effect.Effect<A, Error | readonly Error[], Runtime['Services']>;

type CleanContribution = Omit<(typeof clean)['options']['Encoded'], 'cache' | 'dryRun'> & { readonly [Field in (typeof CLEAN_TARGET_FIELDS)[number]]?: TargetConfiguration[Field] | undefined };

type TargetRow = ({ readonly name: string; readonly verb?: never; readonly tool?: never } | { readonly name?: never; readonly verb: string; readonly tool?: string }) & {
    readonly target: TargetConfiguration;
    readonly release?: boolean;
    readonly technology?: string | null;
    readonly merge?: boolean;
};

type Described = Pick<TargetRow, 'technology'> & { readonly description?: string; readonly help?: string };

interface ProjectDefinition extends Omit<ProjectConfiguration, 'root' | 'targets'> {
    readonly targets?: Record.ReadonlyRecord<string, TargetConfiguration> | readonly TargetRow[];
    readonly clean?: CleanContribution;
}

interface StampTrackers {
    readonly sources: readonly string[];
    readonly listings: readonly string[];
    readonly installed: readonly string[];
    readonly environment: readonly string[];
    readonly executables?: readonly string[];
}

interface NodeResult extends Partial<StampTrackers> {
    readonly projects?: Record.ReadonlyRecord<string, ProjectDefinition>;
    readonly externalNodes?: Record.ReadonlyRecord<string, ProjectGraphExternalNode>;
    readonly edges?: readonly RawProjectGraphDependency[];
    readonly warnings?: readonly string[];
}

interface Plugin<Options> extends CreateNodesContext {
    readonly options: Options;
    readonly configFiles: readonly string[];
    readonly pluginName: string;
    readonly exec: () => string;
    readonly execWords: () => readonly string[];
    readonly executor: (name: string) => string;
    readonly nxExecutor: (name: string) => string;
    readonly targetName: (verb: string, tool?: string) => string;
    readonly isProject: (root: string) => boolean;
    readonly input: (root: string) => 'production' | 'default';
    readonly relativize: (absolutePath: string) => string;
    readonly readJson: <A>(file: string, schema: Schema.Decoder<A, never>) => Option.Option<A>;
    readonly readDeclaredProjectName: (root: string) => Option.Option<string>;
    readonly readProjectName: (root: string, fallback?: string) => string;
    readonly readDeclaredTargets: (root: string) => Record.ReadonlyRecord<string, unknown>;
    readonly resolveOutput: (template: string, root: string, projectName?: string) => string;
    readonly env: (name: string) => Option.Option<string>;
    readonly unregistered: (root: string, extraSources?: readonly string[]) => NodeResult;
    readonly glob: (globs: readonly string[], exclude?: readonly string[]) => Effect.Effect<readonly (readonly string[])[], Cause.UnknownError>;
    readonly platformInput: ReturnType<typeof NxWorkspace.platformInput>;
    readonly pack: (root: string, archive: { readonly name: string; readonly outputPath: string; readonly projectName?: string; readonly dependsOn: readonly string[]; readonly metadata: NonNullable<TargetConfiguration['metadata']> }) => TargetRow;
    readonly install: (target: { readonly dependsOn: readonly string[]; readonly options?: object; readonly metadata: NonNullable<TargetConfiguration['metadata']> }) => TargetRow;
    readonly publish: (target: Described & { readonly dependsOn?: readonly string[]; readonly files?: readonly string[] } & ({ readonly executor?: never; readonly options: (typeof releasePublish)['options']['Encoded'] } | { readonly executor: string; readonly options: object })) => TargetRow;
    readonly upgrade: (target: Described & { readonly dependsOn?: readonly string[]; readonly parallelism?: boolean; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly options: (typeof upgrade)['options']['Encoded'] }) => TargetRow;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const NON_FORWARDING_VERBS = new Set(['build', 'codegen', 'typegen']);
const RELEASE_PUBLISH = 'nx-release-publish';
const TOOL_SEPARATOR = '--';
const PROJECT_MANIFESTS = ['project.json', 'package.json'] as const;
const SCOPED_EXECUTORS = new Set(['run', 'clean', 'upgrade'].map((name) => `${NxWorkspace.library.name}:${name}`));
const SPREAD_OPTION_KEYS = new Set(['commands', 'directories', 'folders', 'patterns', 'cacheCommands', 'cacheFolders', 'cachePatterns']);
const CLEAN_TARGET_FIELDS = ['configurations', 'dependsOn', 'parallelism', 'metadata'] as const;
const DIGEST_CACHE_KEY = '__plugin_digest__';

// --- [MODELS] --------------------------------------------------------------------------

class DigestCache extends Schema.Opaque<DigestCache>()(
    Schema.Struct({
        files: Schema.Array(Schema.String),
        hashes: Schema.String.pipe(Schema.NullOr, Schema.Array),
        manifest: Schema.optionalKey(Schema.String),
        manifestHash: Schema.String,
        code: Schema.String,
    }),
) {}

class ProjectName extends Schema.Opaque<ProjectName>()(Schema.Struct({ name: Schema.NonEmptyString })) {}

const PackageName = Schema.Union([Schema.Struct({ nx: ProjectName }), ProjectName]);

const DeclaredTargets = Schema.Struct({ targets: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });

const PackageTargets = Schema.Struct({ nx: DeclaredTargets.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ targets: {} }))) });

const decodeTargetOverrides = Schema.decodeUnknownSync(Schema.Record(Schema.String, Schema.NonEmptyString));
const decodeDigestCache = Schema.decodeUnknownOption(DigestCache);
const decodeStatedOutputs = Schema.decodeUnknownOption(Schema.Struct({ outputs: Schema.Array(Schema.Unknown) }));
const decodePlatforms = Schema.decodeUnknownOption(Schema.Array(Schema.Unknown));
const isPlatform = Schema.is(NxWorkspace.Platform);

// --- [SERVICES] ------------------------------------------------------------------------

const fileHashes = NxWorkspace.makeMemory<string, string | null>();
const fileImports = NxWorkspace.makeMemory<string, readonly (readonly [specifier: string, file: string])[]>();
const realpaths = NxWorkspace.makeMemory<string, string>();
const manifests = NxWorkspace.makeMemory<string, Map<string, string | undefined>>();
const resolvedTargets = NxWorkspace.makeMemory<string, Map<string, Result.Result<string, string | undefined>>>();
const sourceGroupHashes = NxWorkspace.makeMemory<string, Promise<string>>();
const listingGlobs = NxWorkspace.makeMemory<string, Promise<readonly string[]>>();
const installedHashes = NxWorkspace.makeMemory<string, string>();
const executablePaths = NxWorkspace.makeMemory<string, string | null>();
const codeDigests = NxWorkspace.makeMemory<string, { readonly files: readonly string[]; readonly code: string }>();
const workspaceMatchers = new Map<string, { readonly stamp: string; readonly match: (relativePath: string) => boolean }>();
const executorClosures = new Map<string, Map<string, { readonly files: readonly string[]; readonly stamp: string; readonly modules: readonly string[]; readonly packages: readonly string[] }>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPluginDisabled = (pluginName: string): boolean =>
    Option.fromUndefinedOr(env['NX_DISABLE_PLUGINS']).pipe(
        Option.map((raw) => new Set(raw.split(',').map(String.trim).filter(String.isNonEmpty))),
        Option.exists((disabled) => {
            const slug = NxWorkspace.slug(pluginName);
            return disabled.has(pluginName) || disabled.has(slug) || disabled.has(slug.replace(/^rasm-nx-/u, ''));
        }),
    );

const hashFileMemo = (at: string): string | null => fileHashes().getOrInsertComputed(at, () => hashFile(at));

const realpathMemo = (at: string): string => realpaths().getOrInsertComputed(at, () => UndefinedOr.liftThrowable((file: string) => realpathSync(file))(at) ?? at);

const manifestMemo = (specifier: string, file: string): string | undefined =>
    manifests()
        .getOrInsertComputed(file, () => new Map())
        .getOrInsertComputed(specifier, () => NxWorkspace.findManifest(specifier, file));

const batchMissing = <K, V>({ keys, keyOf, store, fetch, fallback }: { readonly keys: readonly K[]; readonly keyOf: (item: K) => string; readonly store: Map<string, Promise<V>>; readonly fetch: (missed: Array.NonEmptyReadonlyArray<K>) => Promise<readonly V[]>; readonly fallback: V }): readonly Promise<V>[] => {
    const keyed = keys.map((item) => [keyOf(item), item] as const);
    const missed = [...new Map(keyed.filter(([key]) => !store.has(key)))];
    const pending = Array.isArrayNonEmpty(missed) ? fetch(Array.map(missed, ([, item]) => item)) : Promise.resolve(Array.empty<V>());
    missed.forEach(([key], index) => {
        store.set(
            key,
            pending
                .then((values) => values[index] ?? fallback)
                .catch((error: unknown) => {
                    store.delete(key);
                    throw error;
                }),
        );
    });
    return keyed.map(([key]) => store.get(key) ?? Promise.resolve(fallback));
};

const toEffect = <A>(value: MaybeAsync<A>): Effect.Effect<A, Error> =>
    Effect.isEffect(value)
        ? Effect.flatMap(
              Effect.promise(() => import('#/runtime')),
              ({ Runtime }) => Runtime.provide(value),
          )
        : Effect.promise(() => Promise.resolve(value));

const resolveImports: (files: readonly string[], follow: (at: string) => boolean, seen?: ReadonlySet<string>) => Effect.Effect<readonly string[]> = Effect.fnUntraced(function* (files, follow, seen = new Set(files)) {
    const imports = fileImports();
    const targets = resolvedTargets();
    const uncached = files.filter((file) => !imports.has(file));
    const scanned = Array.isReadonlyArrayNonEmpty(uncached) ? (yield* Effect.promise(() => import('nx/src/native'))).findImports({ [NxWorkspace.library.name]: uncached }) : [];
    const grouped = Array.groupBy(scanned, Struct.get('file'));
    const pairs = files.flatMap((file) => imports.getOrInsertComputed(file, () => (grouped[file] ?? []).flatMap(({ staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const))));
    const resolutions = pairs.map(([specifier, file]) =>
        isBuiltin(specifier) || (!/^(?:[.#/]|file:)/u.test(specifier) && !Option.exists(Option.fromUndefinedOr(manifestMemo(specifier, file)), (manifest) => follow(manifest) || follow(realpathMemo(manifest))))
            ? Result.fail(undefined)
            : targets.getOrInsertComputed(file, () => new Map()).getOrInsertComputed(specifier, () => Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => manifestMemo(specifier.startsWith('#') ? pathToFileURL(file).href : specifier, file) })),
    );
    const [modules, unresolved] = Array.partition(resolutions, (entry) => entry);
    const next = Array.dedupe(modules).filter((at) => isAbsolute(at) && follow(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathMemo(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? yield* resolveImports(next, follow, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(follow).map((folder) => join(folder, '**/*')), ...rest];
});

const computeStamps = (workspaceRoot: string, entries: readonly StampTrackers[]): Promise<readonly string[]> =>
    Array.match(entries, {
        onEmpty: () => Promise.resolve(Array.empty<string>()),
        onNonEmpty: (nonEmpty) => {
            const sourcePromises = batchMissing({
                keys: nonEmpty.map(Struct.get('sources')),
                keyOf: (sources) => hashArray([...sources]),
                store: sourceGroupHashes(),
                fetch: (groups) =>
                    hashMultiGlobWithWorkspaceContext(
                        workspaceRoot,
                        groups.map((group) => [...group]),
                    ),
                fallback: '',
            });
            const listingPromises = batchMissing({
                keys: nonEmpty.flatMap(Struct.get('listings')),
                keyOf: Function.identity,
                store: listingGlobs(),
                fetch: (patterns) => multiGlobWithWorkspaceContext(workspaceRoot, [...patterns]),
                fallback: Array.empty<string>(),
            });
            const precomputed = nonEmpty.map(({ installed, environment, executables = [] }) => ({
                installedHash: installedHashes().getOrInsertComputed(hashArray([...installed]), () => hashObject(installed.map((at) => [at, hashFileMemo(at)]))),
                envHash: hashObject(
                    environment.flatMap((name): readonly (readonly [string, string | null])[] =>
                        name.endsWith('*')
                            ? Array.sortWith(
                                  Array.filterMap(Record.toEntries(env), ([key, value]) => (key.startsWith(name.slice(0, -1)) && Predicate.isString(value) ? Result.succeed([key, value] as const) : Result.failVoid)),
                                  ([key]) => key,
                                  Order.String,
                              )
                            : [[name, env[name] ?? null] as const],
                    ),
                ),
                executables,
            }));
            const offsets = Array.scan(
                nonEmpty.map((entry) => entry.listings.length),
                0,
                (total, count) => total + count,
            );
            return Promise.all([Promise.all(sourcePromises), Promise.all(listingPromises), nonEmpty.some((entry) => (entry.executables?.length ?? 0) > 0) ? import('which') : Promise.resolve(undefined)]).then(([sourceHashes, listed, whichModule]) =>
                precomputed.map(({ installedHash, envHash, executables }, index) => {
                    const start = offsets[index] ?? 0;
                    return hashArray([
                        sourceHashes[index] ?? '',
                        hashArray(
                            listed
                                .slice(start, offsets[index + 1] ?? start)
                                .flat()
                                .toSorted(),
                        ),
                        installedHash,
                        envHash,
                        ...(executables.length > 0 && whichModule !== undefined
                            ? [
                                  hashObject(
                                      executables.map((cmd) => {
                                          const resolved = executablePaths().getOrInsertComputed(cmd, () => whichModule.default.sync(cmd, { nothrow: true }));
                                          return [cmd, resolved === null ? null : [resolved, hashFileMemo(resolved)]] as const;
                                      }),
                                  ),
                              ]
                            : []),
                    ]);
                }),
            );
        },
    });

const extendDependencies = <A>(items: readonly A[]): (A | '...')[] => (items[0] === '...' ? [...items] : ['...', ...items]);

const joinLists = (earlier: Record.ReadonlyRecord<string, unknown>, later: Record.ReadonlyRecord<string, unknown>, stated: readonly Record.ReadonlyRecord<string, unknown>[] = [earlier, later]) =>
    Record.filter(
        Record.fromIterableWith(Array.dedupe([...Record.keys(earlier), ...Record.keys(later)]), (key) => [key, Array.dedupe([earlier[key], later[key]].flatMap((held) => (Array.isArray(held) ? held : [])))] as const),
        (joined, key) => (Array.isArray(earlier[key]) || Array.isArray(later[key])) && (joined.length > 0 || stated.some((held) => key in held)),
    );

const resolveTargetName = (options: unknown, verb: string, tool?: string): string => {
    const key = tool === undefined ? verb : `${verb}-${tool}`;
    const candidate = Predicate.isObject(options) ? options[`${String.camelCase(key)}TargetName`] : undefined;
    const fallback = tool === undefined ? verb : `${verb}${TOOL_SEPARATOR}${tool}`;
    return Predicate.isString(candidate) && String.isNonEmpty(candidate) ? candidate : fallback;
};

const stepExecutors = ({ options, configurations = {} }: TargetConfiguration): readonly string[] =>
    [options, ...Record.values<string, unknown>(configurations)].flatMap((held) => (Predicate.isObject(held) && Array.isArray(held['commands']) ? held['commands'].flatMap((entry: unknown) => (Predicate.hasProperty(entry, 'executor') && Predicate.isString(entry.executor) ? [entry.executor] : [])) : []));

const spreadTarget = (target: TargetConfiguration): TargetConfiguration => {
    const stated: unknown = target.options;
    const scoped = SCOPED_EXECUTORS.has(target.executor ?? '') && Predicate.isObject(stated) && (Array.isArray(stated['commands']) || Array.isArray(stated['cacheCommands']));
    const cwd = scoped && Predicate.isString(stated['cwd']) ? stated['cwd'] : undefined;
    const shared = scoped && Predicate.isObject(stated['env']) ? stated['env'] : undefined;
    const options = Predicate.isObject(stated)
        ? Record.filterMap(stated, (value, key) =>
              (key === 'cwd' && cwd !== undefined) || (key === 'env' && shared !== undefined)
                  ? Result.failVoid
                  : Result.succeed(
                        SPREAD_OPTION_KEYS.has(key) && Array.isArray(value)
                            ? extendDependencies(
                                  (key === 'commands' || key === 'cacheCommands') && (cwd !== undefined || shared !== undefined)
                                      ? value.map((entry: unknown) => {
                                            const command = Array.isArray(entry) ? { command: entry } : entry;
                                            const ownCwd = Predicate.hasProperty(command, 'cwd') && Predicate.isString(command.cwd) ? command.cwd : cwd;
                                            const ownEnv = Predicate.hasProperty(command, 'env') && Predicate.isObject(command.env) ? { ...shared, ...command.env } : shared;
                                            return entry === '...' || !Predicate.isObject(command) || 'executor' in command ? entry : { ...command, ...(ownCwd !== undefined && { cwd: ownCwd }), ...(ownEnv !== undefined && { env: ownEnv }) };
                                        })
                                      : value,
                              )
                            : value,
                    ),
          )
        : stated;
    return {
        ...target,
        ...(target.dependsOn !== undefined && { dependsOn: extendDependencies(target.dependsOn) }),
        ...(target.inputs !== undefined && { inputs: extendDependencies(target.inputs) }),
        ...(target.outputs !== undefined && { outputs: extendDependencies(target.outputs) }),
        ...(options !== undefined && { options }),
    };
};

const describe = ({ description, help }: Described): NonNullable<TargetConfiguration['metadata']> => ({ ...(description !== undefined && { description }), ...(help !== undefined && { help: { command: help, example: { options: { dryRun: true } } } }) });

const emitWarnings = (warnings: readonly string[]) => {
    warnings.forEach((warning) => emitPluginWorkerLog('warn', warning));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Plugin = Object.assign(
    <Options, Encoded>(
        spec: ({ readonly name: string; readonly module?: string } | { readonly name?: string; readonly module: string }) & {
            readonly glob: string;
            readonly options: Schema.Codec<Options, Encoded>;
            readonly technology?: string;
            readonly versionActions?: string | true;
            readonly dependencies?: true | ((context: CreateDependenciesContext) => MaybeAsync<readonly RawProjectGraphDependency[]>);
            readonly hooks?: {
                readonly preTasksExecution?: (options: Options, context: Parameters<PreTasksExecution>[1] & Pick<Plugin<Options>, 'targetName'>) => MaybeAsync<void>;
                readonly postTasksExecution?: (options: Options, context: Parameters<PostTasksExecution>[1] & Pick<Plugin<Options>, 'targetName'>) => MaybeAsync<void>;
            };
            readonly nodes: (missed: Array.NonEmptyReadonlyArray<string>, context: Plugin<Options>) => MaybeAsync<(file: string) => MaybeAsync<NodeResult | undefined>>;
        },
    ): NxPlugin<Encoded & TargetNames> => {
        const decodePluginOptions = Schema.decodeUnknownSync(spec.options);
        const decodeOptions = (raw: unknown) => {
            decodeTargetOverrides(Record.filter(Predicate.isObject(raw) ? raw : {}, (_, key) => key.endsWith('TargetName')));
            return decodePluginOptions(raw ?? {});
        };
        const pluginName = spec.name ?? (spec.module === undefined ? '' : NxWorkspace.readPackageManifest(spec.module).name);
        const versionActions = spec.versionActions === true ? `${pluginName}/version-actions` : spec.versionActions;
        const links = new Map<string, Map<string, readonly RawProjectGraphDependency[]>>();
        const loadedDigest = new Map<string, string>();

        const { dependencies } = spec;
        const createDependencies: CreateDependencies<Encoded & TargetNames> | undefined =
            dependencies === undefined
                ? undefined
                : (_, context: CreateDependenciesContext) =>
                      isPluginDisabled(pluginName)
                          ? Promise.resolve(Array.empty<RawProjectGraphDependency>())
                          : Promise.all([
                                Array.match([...(links.get(context.workspaceRoot)?.values() ?? [])].flat(), {
                                    onEmpty: () => Array.empty<RawProjectGraphDependency>(),
                                    onNonEmpty: (edges) =>
                                        Promise.all([import('@nx/devkit'), import('@nx/devkit/internal')]).then(([{ DependencyType }, { createProjectRootMappingsFromProjectConfigurations }]) => {
                                            const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
                                            const findNode = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
                                            return Array.filterMap(
                                                edges,
                                                Filter.fromPredicateOption((edge) =>
                                                    Option.map(Option.all({ source: findNode(edge.source), target: findNode(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                                                        edge.type === DependencyType.static && edge.sourceFile !== undefined && context.fileMap.projectFileMap[source]?.some(({ file }) => file === edge.sourceFile) !== true ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                                                    ),
                                                ),
                                            );
                                        }),
                                }),
                                dependencies === true ? [] : Effect.runPromise(toEffect(dependencies(context))),
                            ]).then(Array.flatten);

        const hook =
            <Context>(run: (options: Options, context: Context & Pick<Plugin<Options>, 'targetName'>) => MaybeAsync<void>) =>
            (raw: (Encoded & TargetNames) | undefined, context: Context) =>
                isPluginDisabled(pluginName) ? Promise.resolve() : Effect.runPromise(toEffect(run(decodeOptions(raw), { ...context, targetName: (verb, tool) => resolveTargetName(raw, verb, tool) })));
        const preTasksExecution: PreTasksExecution<Encoded & TargetNames> | undefined = spec.hooks?.preTasksExecution === undefined ? undefined : hook<Parameters<PreTasksExecution>[1]>(spec.hooks.preTasksExecution);
        const postTasksExecution: PostTasksExecution<Encoded & TargetNames> | undefined = spec.hooks?.postTasksExecution === undefined ? undefined : hook<Parameters<PostTasksExecution>[1]>(spec.hooks.postTasksExecution);

        return {
            name: pluginName,
            createNodes: [
                spec.glob,
                (files, raw, context) =>
                    isPluginDisabled(pluginName)
                        ? Promise.resolve(Array.empty<readonly [string, CreateNodesResult]>())
                        : NxWorkspace.withMemory(() => {
                              const { workspaceRoot } = context;
                              const rootEdges = links.getOrInsertComputed(workspaceRoot, () => new Map());
                              rootEdges.clear();
                              return Array.match(files, {
                                  onEmpty: () => Promise.resolve(Array.empty<readonly [string, CreateNodesResult]>()),
                                  onNonEmpty: () => {
                                      const fresh = NxWorkspace.freshOnDisk();
                                      const cachePrefix = NxWorkspace.dataDirectory(workspaceRoot, NxWorkspace.slug(pluginName));
                                      const cachePath = `${cachePrefix}.hash`;
                                      const cache = new PluginCache<
                                          readonly (StampTrackers & {
                                              readonly code: string;
                                              readonly stamp: string;
                                              readonly result: CreateNodesResult;
                                              readonly warnings: readonly string[];
                                              readonly edges: readonly RawProjectGraphDependency[];
                                          })[]
                                      >(cachePath);
                                      const envGeneration = getDaemonClientEnvGeneration();
                                      const digests = codeDigests();
                                      const cachedMemory = digests.get(spec.module ?? pluginName);
                                      const portablePath = (at: string) => {
                                          const rel = NxWorkspace.relativize(workspaceRoot, at);
                                          return NxWorkspace.isWorkspacePath(rel) ? rel : at;
                                      };
                                      const resolvePortable = (at: string) => (isAbsolute(at) ? at : join(workspaceRoot, at));
                                      const digestPromise: Promise<{ readonly files: readonly string[]; readonly code: string; readonly writeDigest?: () => void }> =
                                          cachedMemory === undefined
                                              ? UndefinedOr.match(spec.module, {
                                                    onUndefined: () => Promise.resolve({ files: Array.empty<string>(), code: hashArray([pluginName, NxWorkspace.library.version ?? '']) }),
                                                    onDefined: (url) => {
                                                        const digestCache = new PluginCache<typeof DigestCache.Encoded>(`${cachePrefix}-digest.hash`);
                                                        const manifest = NxWorkspace.findManifest(url);
                                                        const manifestPortable = UndefinedOr.map(manifest, portablePath);
                                                        const manifestHash = manifest === undefined ? '' : (hashFileMemo(manifest) ?? '');
                                                        return decodeDigestCache(digestCache.get(DIGEST_CACHE_KEY)).pipe(
                                                            Option.filter((entry) => entry.manifest === manifestPortable && entry.manifestHash === manifestHash && entry.files.every((file, index) => hashFileMemo(resolvePortable(file)) === entry.hashes[index])),
                                                            Option.match({
                                                                onSome: (entry) => Promise.resolve({ files: entry.files.map(resolvePortable), code: entry.code }),
                                                                onNone: () => {
                                                                    const owner = UndefinedOr.map(manifest, dirname);
                                                                    return Effect.runPromise(
                                                                        resolveImports(
                                                                            [fileURLToPath(url), ...Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(url).resolve)('#/worker')), import.meta.filename],
                                                                            (at) => !realpathMemo(at).split(sep).includes('node_modules') || (owner !== undefined && NxWorkspace.isContained(relative(owner, at))),
                                                                        ),
                                                                    ).then((resolved) => {
                                                                        const read = Array.dedupe(resolved).filter((at) => !at.endsWith('/**/*'));
                                                                        const hashes = read.map(hashFileMemo);
                                                                        const code = hashArray([pluginName, NxWorkspace.library.version ?? '', manifestHash, ...hashes.map((hash) => hash ?? '')]);
                                                                        digestCache.set(DIGEST_CACHE_KEY, { files: read.map(portablePath), hashes, ...(manifestPortable !== undefined && { manifest: manifestPortable }), manifestHash, code });
                                                                        return {
                                                                            files: read,
                                                                            code,
                                                                            writeDigest: () => {
                                                                                (getDaemonClientEnvGeneration() === envGeneration ? [digestCache] : []).forEach((held) => {
                                                                                    held.writeToDisk();
                                                                                });
                                                                            },
                                                                        };
                                                                    });
                                                                },
                                                            }),
                                                        );
                                                    },
                                                })
                                              : Promise.resolve(cachedMemory);
                                      const scope = `${hashObject({ root: NxWorkspace.relativize(dirname(cachePath), workspaceRoot), options: raw ?? {} })}/`;
                                      const keyFor = (file: string) => scope + normalizePath(file);
                                      const saveCache = (dirty: boolean) => {
                                          const activeKeys = new Set(files.map(keyFor));
                                          const { entries, accessOrder } = cache.toSerializable();
                                          const keep = (key: string) => !key.startsWith(scope) || activeKeys.has(key);
                                          const pruned = Record.filter(entries, (_, key) => keep(key));
                                          const prunedOrder = accessOrder.filter(keep);
                                          const prunedAny = Struct.keys(pruned).length < Struct.keys(entries).length;
                                          ((dirty || prunedAny) && getDaemonClientEnvGeneration() === envGeneration ? [new PluginCache(cachePath, pruned, prunedOrder)] : []).forEach((held) => {
                                              held.writeToDisk();
                                          });
                                      };
                                      return digestPromise
                                          .then((digest) => {
                                              digests.set(spec.module ?? pluginName, { files: digest.files, code: digest.code });
                                              const expectedCode = loadedDigest.getOrInsertComputed(workspaceRoot, () => digest.code);
                                              const current = fresh ? digest.code === expectedCode : true;
                                              const candidates = current ? files.flatMap((file) => Array.fromNullishOr(cache.get(keyFor(file))?.find((entry) => entry.code === digest.code)).map((entry) => ({ file, entry }))) : [];
                                              return computeStamps(workspaceRoot, candidates.map(Struct.get('entry'))).then((stamps) => {
                                                  const hits = new Map(candidates.flatMap(({ file, entry }, index) => (entry.stamp === stamps[index] ? [[file, entry] as const] : [])));
                                                  hits.forEach((entry, file) => {
                                                      emitWarnings(entry.warnings);
                                                      rootEdges.set(file, entry.edges);
                                                  });
                                                  return {
                                                      digest,
                                                      current,
                                                      hits,
                                                      hitResults: hits
                                                          .entries()
                                                          .map(([file, { result }]) => [file, result] as const)
                                                          .toArray() satisfies CreateNodesResultArray,
                                                  };
                                              });
                                          })
                                          .then(({ digest, current, hits, hitResults }) =>
                                              Array.match(
                                                  files.filter((file) => !hits.has(file)),
                                                  {
                                                      onEmpty: () => {
                                                          digest.writeDigest?.();
                                                          saveCache(false);
                                                          return hitResults;
                                                      },
                                                      onNonEmpty: (missed) =>
                                                          Effect.gen(function* () {
                                                              const options = decodeOptions(raw);
                                                              const [{ AggregateCreateNodesError, detectPackageManager, getPackageManagerCommand }, { buildPackageJsonPatterns, buildPackageJsonWorkspacesMatcher, getNamedInputs, interpolate, mergeTargetConfigurations, parseExecutor, quoteShellArg }, { coerceToError }] =
                                                                  yield* Effect.promise(() => Promise.all([import('@nx/devkit'), import('@nx/devkit/internal'), import('nx/src/project-graph/error-types')]));
                                                              const quoteCommand = (command: unknown): unknown => {
                                                                  const words = Array.isArray(command) && command.every(Predicate.isString) ? command.map(quoteShellArg).join(' ') : command;
                                                                  return Predicate.hasProperty(words, 'command') ? Struct.evolve(words, { command: quoteCommand }) : words;
                                                              };
                                                              const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });
                                                              const stamp = hashArray(NxWorkspace.MANIFESTS.map((at) => hashFileMemo(join(workspaceRoot, at)) ?? ''));
                                                              const workspace = Option.fromUndefinedOr(workspaceMatchers.get(workspaceRoot)).pipe(
                                                                  Option.filter((cached) => env['VITEST'] !== 'true' && cached.stamp === stamp),
                                                                  Option.getOrElse(() => ({ stamp, match: buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file)))) })),
                                                              );
                                                              workspaceMatchers.set(workspaceRoot, workspace);
                                                              const isProject = (root: string) => {
                                                                  const dir = NxWorkspace.normalizeRoot(root);
                                                                  return existsSync(join(workspaceRoot, dir, 'project.json')) || (workspace.match(posix.join(dir, 'package.json')) && existsSync(join(workspaceRoot, dir, 'package.json')));
                                                              };
                                                              const declaredNames = new Map<string, Option.Option<string>>();
                                                              const readExec = Function.memoize(({ workspaceRoot: root }: CreateNodesContext) => getPackageManagerCommand(detectPackageManager(root), root).exec);
                                                              const readJson = <A>(file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.liftThrowable(readJsonFile)(isAbsolute(file) ? file : join(workspaceRoot, file)).pipe(Option.flatMap(Schema.decodeUnknownOption(schema)));
                                                              const readDeclaredProjectName = (root: string): Option.Option<string> => {
                                                                  const dir = NxWorkspace.normalizeRoot(root);
                                                                  return declaredNames.getOrInsertComputed(dir, () =>
                                                                      readJson(posix.join(dir, 'project.json'), ProjectName).pipe(
                                                                          Option.map(Struct.get('name')),
                                                                          Option.orElse(() => readJson(posix.join(dir, 'package.json'), PackageName).pipe(Option.map((decoded) => ('nx' in decoded ? decoded.nx.name : decoded.name)))),
                                                                      ),
                                                                  );
                                                              };
                                                              const readProjectName = (root: string, fallback?: string): string => {
                                                                  const dir = NxWorkspace.normalizeRoot(root);
                                                                  return Option.getOrElse(readDeclaredProjectName(dir), () => fallback ?? (dir === '.' ? basename(workspaceRoot) : posix.basename(dir)));
                                                              };
                                                              const inputOf = (root: string) => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default');
                                                              const resolveOutput = (template: string, root: string, projectName?: string) => {
                                                                  const dir = NxWorkspace.normalizeRoot(root);
                                                                  const interpolated = interpolate(normalizePath(template).replace(/^\/+/u, ''), { workspaceRoot: '.', projectRoot: dir, projectName: projectName ?? readProjectName(dir) });
                                                                  return NxWorkspace.normalizeRoot(interpolated).replace(/^\/+/u, '');
                                                              };
                                                              const pluginContext: Plugin<Options> = {
                                                                  ...context,
                                                                  options,
                                                                  configFiles: files,
                                                                  pluginName,
                                                                  exec: () => readExec(context),
                                                                  execWords: () => readExec(context).split(/\s+/u).filter(String.isNonEmpty),
                                                                  executor: (name) => `${pluginName}:${name}`,
                                                                  nxExecutor: (name) => `${NxWorkspace.library.name}:${name}`,
                                                                  targetName: (verb, tool) => resolveTargetName(raw, verb, tool),
                                                                  isProject,
                                                                  input: inputOf,
                                                                  relativize: (absolutePath) => NxWorkspace.relativize(workspaceRoot, absolutePath),
                                                                  readJson,
                                                                  readDeclaredProjectName,
                                                                  readProjectName,
                                                                  readDeclaredTargets: (root) => {
                                                                      const dir = NxWorkspace.normalizeRoot(root);
                                                                      return {
                                                                          ...Option.match(readJson(posix.join(dir, 'package.json'), PackageTargets), { onNone: Record.empty, onSome: ({ nx }) => nx.targets }),
                                                                          ...Option.match(readJson(posix.join(dir, 'project.json'), DeclaredTargets), { onNone: Record.empty, onSome: Struct.get('targets') }),
                                                                      };
                                                                  },
                                                                  resolveOutput,
                                                                  env: (name) => Option.liftPredicate(env[name] ?? '', String.isNonEmpty),
                                                                  unregistered: (root, extraSources = []) => {
                                                                      const dir = NxWorkspace.normalizeRoot(root);
                                                                      return { sources: Array.dedupe([...PROJECT_MANIFESTS.map((name) => escapeGlob(posix.join(dir, name))), ...NxWorkspace.MANIFESTS, ...extraSources]) };
                                                                  },
                                                                  glob: (globs, exclude) => Effect.tryPromise({ try: () => multiGlobWithWorkspaceContext(workspaceRoot, [...globs], exclude === undefined ? undefined : [...exclude]), catch: (cause) => new Cause.UnknownError(cause, `workspace glob ${globs.join(' ')}`) }),
                                                                  platformInput: NxWorkspace.platformInput(context.nxJsonConfiguration.namedInputs),
                                                                  pack: (root, { name, outputPath, projectName, dependsOn, metadata }) => {
                                                                      const folder = resolveOutput(outputPath, root, projectName);
                                                                      return {
                                                                          verb: 'pack',
                                                                          release: true,
                                                                          target: {
                                                                              executor: `${NxWorkspace.library.name}:package`,
                                                                              cache: true,
                                                                              dependsOn: [...dependsOn],
                                                                              inputs: [inputOf(root), `^${inputOf(root)}`, { dependentTasksOutputFiles: '**/*' }],
                                                                              outputs: [NxWorkspace.fileset(posix.join(folder, name))],
                                                                              options: { outputPath: folder, name },
                                                                              metadata,
                                                                          },
                                                                      };
                                                                  },
                                                                  install: ({ dependsOn, ...row }) => ({ verb: 'install', target: { executor: `${pluginName}:install`, dependsOn: [...dependsOn], inputs: [{ dependentTasksOutputFiles: '**/*' }], parallelism: false, ...row } }),
                                                                  publish: (row) => ({
                                                                      ...Struct.pick(row, ['technology']),
                                                                      name: RELEASE_PUBLISH,
                                                                      target: {
                                                                          executor: row.executor ?? `${NxWorkspace.library.name}:release-publish`,
                                                                          ...(row.dependsOn !== undefined && { dependsOn: [...row.dependsOn] }),
                                                                          ...(row.files !== undefined && { inputs: row.files.map((glob) => ({ dependentTasksOutputFiles: glob })) }),
                                                                          options: row.options,
                                                                          metadata: describe(row),
                                                                      },
                                                                  }),
                                                                  upgrade: (row) => ({
                                                                      ...Struct.pick(row, ['technology']),
                                                                      verb: 'upgrade',
                                                                      merge: true,
                                                                      target: {
                                                                          executor: `${NxWorkspace.library.name}:upgrade`,
                                                                          ...(row.dependsOn !== undefined && { dependsOn: [...row.dependsOn] }),
                                                                          ...(row.parallelism !== undefined && { parallelism: row.parallelism }),
                                                                          inputs: [...row.inputs],
                                                                          options: row.options,
                                                                          metadata: describe(row),
                                                                      },
                                                                  }),
                                                              };
                                                              const node = yield* toEffect(spec.nodes(missed, pluginContext));
                                                              const [readings, errors] = yield* Effect.partition(
                                                                  missed,
                                                                  (file) =>
                                                                      Effect.suspend(() => toEffect(node(file))).pipe(
                                                                          Effect.map((stated): { readonly file: string; readonly stated: NodeResult } => ({ file, stated: stated ?? {} })),
                                                                          Effect.sandbox,
                                                                          Effect.mapError((cause): [string, Error] => [file, cause.pipe(Cause.squash, coerceToError, (error) => (error.cause === undefined ? error : new Cause.UnknownError(error, `${error.message} (cause: ${Formatter.format(error.cause)})`)))]),
                                                                      ),
                                                                  { concurrency: 'unbounded' },
                                                              );
                                                              const projectEntries = readings.flatMap(({ file, stated }) => Record.toEntries(stated.projects ?? {}).map(([root, project]) => ({ file, root, project })));
                                                              const shaped = projectEntries.map(({ file, root, project }) => {
                                                                  const { clean, release, metadata } = project;
                                                                  const own = (Array.isArray<ProjectDefinition['targets']>(project.targets) ? project.targets : Record.toEntries(project.targets ?? {}).map(([name, target]): TargetRow => ({ name, target }))).map((row) => {
                                                                      const base = row.merge === true ? spreadTarget(row.target) : row.target;
                                                                      const annotated = {
                                                                          ...(row.technology !== undefined && row.technology !== null && { technologies: [row.technology] }),
                                                                          ...base.metadata,
                                                                      };
                                                                      return { name: row.name ?? resolveTargetName(raw, row.verb, row.tool), target: { ...base, ...(Struct.keys(annotated).length > 0 && { metadata: annotated }) }, release: row.release === true, suppressed: row.technology === null };
                                                                  });
                                                                  const merged = Array.reduce(own, Record.empty<string, TargetConfiguration>(), (held, { name, target }) => ({
                                                                      ...held,
                                                                      [name]: Option.match(Record.get(held, name), {
                                                                          onNone: () => target,
                                                                          onSome: (earlier): TargetConfiguration => {
                                                                              const combined = mergeTargetConfigurations(target, earlier, undefined, undefined, undefined, false);
                                                                              const baseOptions = Predicate.isObject(earlier.options) ? earlier.options : {};
                                                                              const ownOptions = Predicate.isObject(target.options) ? target.options : {};
                                                                              const configured = { ...earlier.configurations, ...target.configurations };
                                                                              const technologies = Array.dedupe([...(earlier.metadata?.technologies ?? []), ...(target.metadata?.technologies ?? [])]);
                                                                              return {
                                                                                  ...combined,
                                                                                  ...(technologies.length > 0 && { metadata: { ...combined.metadata, technologies } }),
                                                                                  ...(earlier.executor !== undefined &&
                                                                                      earlier.executor === target.executor && {
                                                                                          ...((earlier.parallelism === false || target.parallelism === false) && { parallelism: false }),
                                                                                          ...((earlier.dependsOn !== undefined || target.dependsOn !== undefined) && { dependsOn: Array.dedupe([...(earlier.dependsOn ?? []), ...(target.dependsOn ?? [])]) }),
                                                                                          ...((earlier.syncGenerators !== undefined || target.syncGenerators !== undefined) && { syncGenerators: Array.dedupe([...(earlier.syncGenerators ?? []), ...(target.syncGenerators ?? [])]) }),
                                                                                          ...((earlier.inputs !== undefined || target.inputs !== undefined) && { inputs: Array.dedupe([...(earlier.inputs ?? []), ...(target.inputs ?? [])]) }),
                                                                                          options: { ...baseOptions, ...ownOptions, ...joinLists(baseOptions, ownOptions) },
                                                                                          ...(Struct.keys(configured).length > 0 && {
                                                                                              configurations: Record.map(configured, (_, configuration) => {
                                                                                                  const earlierConfiguration: unknown = earlier.configurations?.[configuration];
                                                                                                  const targetConfiguration: unknown = target.configurations?.[configuration];
                                                                                                  const before = Predicate.isObject(earlierConfiguration) ? earlierConfiguration : {};
                                                                                                  const after = Predicate.isObject(targetConfiguration) ? targetConfiguration : {};
                                                                                                  return { ...before, ...after, ...joinLists({ ...baseOptions, ...Record.filter(before, Predicate.isNotNullish) }, { ...ownOptions, ...Record.filter(after, Predicate.isNotNullish) }, [before, after]) };
                                                                                              }),
                                                                                          }),
                                                                                      }),
                                                                              };
                                                                          },
                                                                      }),
                                                                  }));
                                                                  const platforms = decodePlatforms(metadata?.['platforms']).pipe(
                                                                      Option.map((held) => Array.sort(Array.dedupe(held.filter(isPlatform)), Order.String)),
                                                                      Option.filter((held) => held.length < NxWorkspace.Platform.literals.length),
                                                                  );
                                                                  const described: NonNullable<ProjectConfiguration['metadata']> = { ...Struct.omit(metadata ?? {}, ['platforms']), ...Option.match(platforms, { onNone: () => ({}), onSome: (held) => ({ platforms: held }) }) };
                                                                  const rest = { ...Struct.omit(project, ['targets', 'clean', 'release', 'metadata']), ...(Struct.keys(described).length > 0 && { metadata: described }) };
                                                                  const declared = Record.map(merged, (target): TargetConfiguration => {
                                                                      const states = Array.filterMap([target.options, ...Record.values<string, unknown>(target.configurations ?? {})], Filter.fromPredicateOption(decodeStatedOutputs));
                                                                      return { ...(states.length > 0 && { outputs: Array.dedupe(states.flatMap(({ outputs }) => outputs.keys().toArray())).map((index) => `{options.outputs.${index}}`) }), ...target };
                                                                  });
                                                                  const releaseTargets = Array.dedupe(own.filter(Struct.get('release')).map(Struct.get('name')));
                                                                  const cleaned: CleanContribution = clean ?? {};
                                                                  const cacheExtras = [cleaned.cacheCommands, cleaned.cacheFolders, cleaned.cachePatterns].some((list) => (list?.length ?? 0) > 0);
                                                                  const cacheBase = Predicate.isObject(cleaned.configurations?.['cache']) ? cleaned.configurations['cache'] : undefined;
                                                                  const cacheConfig = cacheExtras || cacheBase !== undefined ? { ...(cacheExtras && { cache: true }), ...cacheBase } : undefined;
                                                                  const configurations = cleaned.configurations !== undefined || cacheConfig !== undefined ? { ...cleaned.configurations, ...(cacheConfig !== undefined && { cache: cacheConfig }) } : undefined;
                                                                  const cleanOptions = Struct.omit(cleaned, CLEAN_TARGET_FIELDS);
                                                                  const combined = Record.union(
                                                                      declared,
                                                                      {
                                                                          ...(releaseTargets.length > 0 && {
                                                                              [resolveTargetName(raw, 'attach')]: { executor: `${NxWorkspace.library.name}:attach`, dependsOn: extendDependencies(releaseTargets), inputs: ['...', { dependentTasksOutputFiles: '**/*' }], configurations: { release: {} } },
                                                                          }),
                                                                          ...((Record.values(declared).some(({ outputs }) => outputs !== undefined && outputs.length > 0) || clean !== undefined) && {
                                                                              [resolveTargetName(raw, 'clean')]: {
                                                                                  ...spreadTarget({
                                                                                      executor: `${NxWorkspace.library.name}:clean`,
                                                                                      ...(cleaned.dependsOn !== undefined && { dependsOn: cleaned.dependsOn }),
                                                                                      ...(cleaned.parallelism !== undefined && { parallelism: cleaned.parallelism }),
                                                                                      ...(Struct.keys(cleanOptions).length > 0 && { options: cleanOptions }),
                                                                                      ...(configurations !== undefined && { configurations }),
                                                                                      ...(cleaned.metadata !== undefined && { metadata: cleaned.metadata }),
                                                                                  }),
                                                                                  inputs: [],
                                                                              },
                                                                          }),
                                                                      },
                                                                      mergeTargetConfigurations,
                                                                  );
                                                                  const resolvedRelease = release !== undefined && versionActions !== undefined && release.version?.versionActions === undefined ? { ...release, version: { versionActions, ...release.version } } : release;
                                                                  return {
                                                                      file,
                                                                      root,
                                                                      rest,
                                                                      combined,
                                                                      executors: Record.values(combined).flatMap((target) => [...Array.fromNullishOr(target.executor), ...stepExecutors(target)]),
                                                                      suppressed: new Set(own.filter(Struct.get('suppressed')).map(Struct.get('name'))),
                                                                      release: resolvedRelease,
                                                                      hasRelease: resolvedRelease !== undefined && Struct.keys(resolvedRelease).length > 0,
                                                                  };
                                                              });
                                                              const closures = executorClosures.getOrInsertComputed(workspaceRoot, () => new Map());
                                                              const resolvedModules = yield* Effect.forEach(
                                                                  Array.dedupe(shaped.flatMap(Struct.get('executors'))),
                                                                  Effect.fnUntraced(function* (executor) {
                                                                      const executorModules = executor.startsWith('nx:')
                                                                          ? { modules: Array.empty<string>(), packages: Array.empty<string>() }
                                                                          : yield* Option.fromUndefinedOr(closures.get(executor)).pipe(
                                                                                Option.filter((prior) => prior.files.length > 0 && hashArray(prior.files.map((at) => hashFileMemo(at) ?? '')) === prior.stamp),
                                                                                Option.match({
                                                                                    onSome: (prior) => Effect.succeed(prior),
                                                                                    onNone: Effect.fnUntraced(function* () {
                                                                                        const [provider, name] = parseExecutor(executor);
                                                                                        const located = Option.fromUndefinedOr(NxWorkspace.findManifest(provider, join(workspaceRoot, 'package.json'))).pipe(
                                                                                            Option.map(realpathMemo),
                                                                                            Option.map((path) => ({ path, packageJson: readJsonFile<PackageJson>(path) })),
                                                                                        );
                                                                                        const owned = Option.filter(located, ({ path }) => Predicate.and(NxWorkspace.isWorkspacePath, isProject)(NxWorkspace.relativize(workspaceRoot, dirname(path))));
                                                                                        const folder = owned.pipe(
                                                                                            Option.flatMapNullishOr(({ path, packageJson }) => (packageJson.executors === undefined ? undefined : join(dirname(path), packageJson.executors))),
                                                                                            Option.flatMapNullishOr((at) => {
                                                                                                const entry = readJsonFile<ExecutorsJson>(at).executors?.[name];
                                                                                                return entry === undefined || Predicate.isString(entry) ? undefined : dirname(join(dirname(at), entry.schema));
                                                                                            }),
                                                                                        );
                                                                                        const computed = yield* Option.match(folder, {
                                                                                            onNone: () =>
                                                                                                Effect.succeed({
                                                                                                    files: Array.empty<string>(),
                                                                                                    stamp: '',
                                                                                                    modules: Array.empty<string>(),
                                                                                                    packages: Option.isNone(owned) && Option.exists(located, ({ packageJson }) => typeof packageJson.version === 'string' && packageJson.version.length > 0) ? [provider] : Array.empty<string>(),
                                                                                                }),
                                                                                            onSome: (at) =>
                                                                                                resolveImports(
                                                                                                    readdirSync(at, { recursive: true, withFileTypes: true })
                                                                                                        .filter((entry) => entry.isFile())
                                                                                                        .map((entry) => join(entry.parentPath, entry.name)),
                                                                                                    (file) => NxWorkspace.isWorkspacePath(relative(workspaceRoot, file)),
                                                                                                ).pipe(
                                                                                                    Effect.map((closure) => {
                                                                                                        const read = closure.filter((file) => !file.endsWith('/**/*'));
                                                                                                        return {
                                                                                                            files: read,
                                                                                                            stamp: hashArray(read.map((file) => hashFileMemo(file) ?? '')),
                                                                                                            modules: Array.dedupe([join(at, '**/*'), ...closure.filter((file) => !NxWorkspace.isContained(relative(at, file)))].map((file) => NxWorkspace.relativize(workspaceRoot, file))),
                                                                                                            packages: Array.empty<string>(),
                                                                                                        };
                                                                                                    }),
                                                                                                ),
                                                                                        });
                                                                                        closures.set(executor, computed);
                                                                                        return computed;
                                                                                    }),
                                                                                }),
                                                                            );
                                                                      return [executor, executorModules] as const;
                                                                  }),
                                                                  { concurrency: 'unbounded' },
                                                              );
                                                              const modules = new Map<string | undefined, readonly string[]>(resolvedModules.map(([executor, { modules: held }]) => [executor, held]));
                                                              const providers = new Map<string | undefined, readonly string[]>(resolvedModules.map(([executor, { packages }]) => [executor, packages]));
                                                              const projects = Array.groupBy(
                                                                  shaped.map(({ file, root, rest, combined, executors, suppressed, release, hasRelease }) => {
                                                                      const finalized = Record.map(combined, (row: TargetConfiguration, name): TargetConfiguration => {
                                                                          const quoted = row.executor === 'nx:run-commands' ? Struct.evolve(row, { options: quoteCommands, configurations: (held = {}) => Record.map(held, quoteCommands) }) : row;
                                                                          const ran = [...Array.fromNullishOr(quoted.executor), ...stepExecutors(quoted)];
                                                                          const moduleInputs = Array.dedupe(ran.flatMap((held) => modules.get(held) ?? [])).map((at) => posix.join('{workspaceRoot}', at));
                                                                          const external = Array.dedupe(ran.flatMap((held) => providers.get(held) ?? []));
                                                                          const explicitEmpty = quoted.inputs !== undefined && Array.isReadonlyArrayEmpty(quoted.inputs);
                                                                          const declared = explicitEmpty ? quoted.inputs : (quoted.inputs ?? (moduleInputs.length > 0 || external.length > 0 ? ['default', '^default'] : undefined));
                                                                          const narrowed = !explicitEmpty && (quoted.executor ?? quoted.command) !== undefined && (quoted.inputs !== undefined || external.length > 0) && declared?.some(Predicate.hasProperty('externalDependencies')) === false;
                                                                          const extraInputs = explicitEmpty ? [] : [...(narrowed ? [{ externalDependencies: external }] : []), ...moduleInputs];
                                                                          const inputs = declared === undefined ? undefined : [...declared, ...extraInputs];
                                                                          const configured = hasRelease && name === RELEASE_PUBLISH ? { ...quoted, configurations: { release: {}, ...quoted.configurations } } : quoted;
                                                                          return {
                                                                              ...configured,
                                                                              ...(inputs !== undefined && { inputs }),
                                                                              ...(spec.technology !== undefined && !suppressed.has(name) && configured.metadata?.technologies === undefined && { metadata: { technologies: [spec.technology], ...configured.metadata } }),
                                                                          };
                                                                      });
                                                                      const aggregates = Record.collect(
                                                                          Array.groupBy(
                                                                              Array.filterMap(
                                                                                  Record.toEntries(finalized),
                                                                                  Filter.fromPredicateOption(([name, target]) => Option.map(String.indexOf(TOOL_SEPARATOR)(name), (at) => ({ verb: name.slice(0, at), target }))),
                                                                              ),
                                                                              Struct.get('verb'),
                                                                          ),
                                                                          (verb, members) =>
                                                                              [
                                                                                  resolveTargetName(raw, verb),
                                                                                  {
                                                                                      executor: 'nx:noop',
                                                                                      dependsOn: [{ target: `${verb}${TOOL_SEPARATOR}*`, ...(!NON_FORWARDING_VERBS.has(verb) && { params: 'forward' as const }) }],
                                                                                      inputs: NxWorkspace.joinInputs([
                                                                                          '...',
                                                                                          { externalDependencies: [] },
                                                                                          ...members.flatMap(({ target: { inputs = ['default', '^default'] } }) => inputs).map((input) => (Predicate.hasProperty(input, 'dependentTasksOutputFiles') ? { ...input, transitive: true } : input)),
                                                                                      ]),
                                                                                  } satisfies TargetConfiguration,
                                                                              ] as const,
                                                                      );
                                                                      const targets = Record.union(Record.fromEntries(aggregates), finalized, (aggregate, own) => mergeTargetConfigurations(own, aggregate));
                                                                      return {
                                                                          file,
                                                                          root,
                                                                          executors,
                                                                          project: {
                                                                              ...rest,
                                                                              ...(hasRelease && { tags: Array.dedupe([...(rest.tags ?? []), 'release']) }),
                                                                              ...(spec.technology !== undefined && rest.metadata?.technologies === undefined && { metadata: { technologies: [spec.technology], ...rest.metadata } }),
                                                                              ...(hasRelease && { release }),
                                                                              ...(Struct.keys(targets).length > 0 && { targets }),
                                                                          } satisfies Omit<ProjectConfiguration, 'root'>,
                                                                      };
                                                                  }),
                                                                  Struct.get('file'),
                                                              );
                                                              const evaluated = readings.map(({ file, stated }) => {
                                                                  const own = projects[file] ?? [];
                                                                  const configured = Record.fromEntries(own.map(({ root, project }) => [root, project] as const));
                                                                  return {
                                                                      file,
                                                                      cacheable: Array.isReadonlyArrayNonEmpty(stated.sources ?? []),
                                                                      entry: {
                                                                          result: {
                                                                              ...(Struct.keys(configured).length > 0 && { projects: configured }),
                                                                              ...(stated.externalNodes !== undefined && Struct.keys(stated.externalNodes).length > 0 && { externalNodes: { ...stated.externalNodes } }),
                                                                          } satisfies CreateNodesResult,
                                                                          sources: Array.dedupe([...(stated.sources ?? []), ...own.flatMap(({ root, executors }) => [...PROJECT_MANIFESTS.map((name) => escapeGlob(posix.join(root, name))), ...executors.flatMap((executor) => modules.get(executor) ?? [])])]),
                                                                          listings: Array.dedupe(stated.listings ?? []),
                                                                          installed: Array.dedupe(stated.installed ?? []),
                                                                          environment: Array.dedupe(stated.environment ?? []),
                                                                          ...(stated.executables !== undefined && { executables: Array.dedupe(stated.executables) }),
                                                                          warnings: stated.warnings ?? [],
                                                                          edges: stated.edges ?? [],
                                                                      },
                                                                  };
                                                              });
                                                              evaluated.forEach(({ file, entry }) => {
                                                                  emitWarnings(entry.warnings);
                                                                  rootEdges.set(file, entry.edges);
                                                              });
                                                              const freshEntries = evaluated.filter(({ cacheable }) => current && cacheable);
                                                              const freshStamps = yield* Effect.promise(() => computeStamps(workspaceRoot, freshEntries.map(Struct.get('entry'))));
                                                              freshEntries.forEach(({ file, entry }, index) => {
                                                                  cache.set(keyFor(file), [{ code: digest.code, stamp: freshStamps[index] ?? '', ...entry }]);
                                                              });
                                                              yield* Effect.sync(() => {
                                                                  digest.writeDigest?.();
                                                                  saveCache(freshEntries.length > 0);
                                                              });
                                                              const results: CreateNodesResultArray = [...hitResults, ...evaluated.map(({ file, entry }) => [file, entry.result] as const)];
                                                              return Array.isReadonlyArrayNonEmpty(errors) ? yield* Effect.die(new AggregateCreateNodesError(errors, results)) : results;
                                                          }).pipe(Effect.runPromise),
                                                  },
                                              ),
                                          );
                                  },
                              });
                          }),
            ] satisfies CreateNodes<Encoded & TargetNames>,
            ...(createDependencies !== undefined && { createDependencies }),
            ...(preTasksExecution !== undefined && { preTasksExecution }),
            ...(postTasksExecution !== undefined && { postTasksExecution }),
        };
    },
    {
        extendDependencies,
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
        help: (command: string, ...args: readonly string[]) => ({ command, example: Array.match(args, { onEmpty: () => ({}), onNonEmpty: (held) => ({ args: [...held] }) }) }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Plugin };
export type { CleanContribution, ProjectDefinition, TargetRow };
