import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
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
    type detectPackageManager,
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
import { Array, Cause, Clock, Effect, FileSystem, Formatter, Function, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import type { clean } from '#/executors/clean/executor';
import type { releasePublish } from '#/executors/release-publish/executor';
import type { upgrade } from '#/executors/upgrade/executor';
import type { Runtime } from '#/runtime';
import type { Inputs } from '#/workspace/inputs';
import { paths } from '#/workspace/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type TargetNames = Readonly<Partial<Record<`${string}TargetName`, string>>>;

type MaybeAsync<A> = A | Promise<A> | Effect.Effect<A, Error | readonly Error[], Runtime['Services']>;

type CleanContribution = Omit<(typeof clean)['options']['Encoded'], 'cache' | 'dryRun'> & { readonly [Field in (typeof CLEAN_TARGET_FIELDS)[number]]?: TargetConfiguration[Field] | undefined };

type TargetRow = ({ readonly name: string; readonly verb?: never; readonly tool?: never } | { readonly name?: never; readonly verb: string; readonly tool?: string }) & {
    readonly target: TargetConfiguration;
    readonly release?: boolean;
    readonly technology?: string | null;
    readonly standalone?: boolean;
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

interface PluginContext<Options> extends CreateNodesContext {
    readonly options: Options;
    readonly configFiles: readonly string[];
    readonly pluginName: string;
    readonly exec: () => string;
    readonly executor: (name: string) => string;
    readonly nxExecutor: (name: string) => string;
    readonly targetName: (verb: string, tool?: string) => string;
    readonly targetGlob: (verb: string) => string;
    readonly toolTarget: typeof toolTarget;
    readonly toolGlob: typeof toolGlob;
    readonly isProject: (root: string) => boolean;
    readonly input: (root: string) => 'production' | 'default';
    readonly relativize: (absolutePath: string) => string;
    readonly readJson: <A>(file: string, schema: Schema.Decoder<A, never>) => Option.Option<A>;
    readonly readDeclaredProjectName: (root: string) => Option.Option<string>;
    readonly readProjectName: (root: string, fallback?: string) => string;
    readonly readDeclaredTargets: (root: string) => Record.ReadonlyRecord<string, unknown>;
    readonly resolveOutput: (template: string, root: string, projectName?: string) => string;
    readonly unregistered: (root: string, extraSources?: readonly string[]) => NodeResult;
    readonly glob: (globs: readonly string[], exclude?: readonly string[]) => Effect.Effect<readonly (readonly string[])[], Cause.UnknownError>;
    readonly joinInputs: typeof Inputs.join;
    readonly platformInput: ReturnType<typeof Inputs.platform>;
    readonly pack: (root: string, archive: { readonly name: string; readonly outputPath: string; readonly dependsOn: readonly string[]; readonly metadata: NonNullable<TargetConfiguration['metadata']> }) => TargetRow;
    readonly install: (target: { readonly dependsOn: readonly string[]; readonly options?: object; readonly metadata: NonNullable<TargetConfiguration['metadata']> }) => TargetRow;
    readonly publish: (target: Described & { readonly dependsOn?: readonly string[]; readonly files?: readonly string[] } & ({ readonly executor?: never; readonly options: (typeof releasePublish)['options']['Encoded'] } | { readonly executor: string; readonly options: object })) => TargetRow;
    readonly upgrade: (tool: string, target: Described & { readonly dependsOn?: readonly string[]; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly options: (typeof upgrade)['options']['Encoded'] }) => TargetRow;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SELECTIVE_VERBS = new Set(['test', 'bench']);
const NON_FORWARDING_VERBS = new Set(['build', 'codegen', 'typegen']);
const EXEC_BY_PM: Readonly<Partial<Record<ReturnType<typeof detectPackageManager>, string>>> = { pnpm: 'pnpm exec', bun: 'bunx', yarn: 'yarn', npm: 'npx' };
const RELEASE_PUBLISH = 'nx-release-publish';
const TOOL_SEPARATOR = '--';
const PROJECT_MANIFESTS = ['project.json', 'package.json'] as const;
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

const TargetOverrides = Schema.Record(Schema.String, Schema.NonEmptyString);

const StatedOutputs = Schema.Struct({ outputs: Schema.Array(Schema.Unknown) });

const Platforms = Schema.Array(Schema.Unknown);

// --- [SERVICES] ------------------------------------------------------------------------

const loadTime = Clock.Clock.defaultValue().currentTimeMillisUnsafe();
const fileHashes = new Map<string, string | null>();
const fileImports = new Map<string, readonly (readonly [specifier: string, file: string])[]>();
const realpaths = new Map<string, string>();
const manifests = new Map<string, string | undefined>();
const resolvedTargets = new Map<string, Result.Result<string, string | undefined>>();
const sourceGroupHashes = new Map<string, Promise<string>>();
const listingGlobs = new Map<string, Promise<readonly string[]>>();
const installedHashes = new Map<string, string>();
const executablePaths = new Map<string, string | null>();
const codeDigests = new Map<string, { readonly files: readonly string[]; readonly code: string }>();
const workspaceMatchers = new Map<string, { readonly stamp: string; readonly match: (relativePath: string) => boolean }>();
const executorClosures = new Map<string, Map<string, { readonly files: readonly string[]; readonly stamp: string; readonly modules: readonly string[] }>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const freshOnDisk = () => env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon() || env['VITEST'] === 'true';

const hashFileMemo = (at: string): string | null => (freshOnDisk() ? hashFile(at) : fileHashes.getOrInsertComputed(at, () => hashFile(at)));

const realpathMemo = (at: string): string => {
    const read = () => UndefinedOr.liftThrowable((file: string) => realpathSync(file))(at) ?? at;
    return freshOnDisk() ? read() : realpaths.getOrInsertComputed(at, read);
};

const manifestMemo = (specifier: string | URL, file: string): string | undefined => (freshOnDisk() ? paths.findManifest(specifier, file) : manifests.getOrInsertComputed(`${Predicate.isString(specifier) ? specifier : specifier.href}\0${file}`, () => paths.findManifest(specifier, file)));

const batchMissing = <K, V>({ keys, keyOf, store, fetch, fallback }: { readonly keys: readonly K[]; readonly keyOf: (item: K) => string; readonly store: Map<string, Promise<V>>; readonly fetch: (missed: Array.NonEmptyReadonlyArray<K>) => Promise<readonly V[]>; readonly fallback: V }): readonly Promise<V>[] => {
    Array.match(
        Array.dedupeWith(
            keys.filter((item) => !store.has(keyOf(item))),
            (left, right) => keyOf(left) === keyOf(right),
        ),
        {
            onEmpty: Function.constVoid,
            onNonEmpty: (unique) => {
                const pending = fetch(unique);
                unique.forEach((item, index) => {
                    const key = keyOf(item);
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
            },
        },
    );
    return keys.map((item) => store.get(keyOf(item)) ?? Promise.resolve(fallback));
};

const toEffect = <A>(value: MaybeAsync<A>): Effect.Effect<A, Error> =>
    Effect.isEffect(value)
        ? Effect.flatMap(
              Effect.promise(() => import('#/runtime')),
              ({ Runtime }) => Runtime.provide(value),
          )
        : Effect.promise(() => Promise.resolve(value));

const resolveImports: (files: readonly string[], follow: (at: string) => boolean, seen?: ReadonlySet<string>) => Effect.Effect<readonly string[]> = Effect.fnUntraced(function* (files, follow, seen = new Set(files)) {
    const fresh = freshOnDisk();
    const uncached = fresh ? [...files] : files.filter((file) => !fileImports.has(file));
    const scanned = Array.isReadonlyArrayNonEmpty(uncached) ? (yield* Effect.promise(() => import('nx/src/native'))).findImports({ [paths.library.name]: uncached }) : [];
    const grouped = Array.groupBy(scanned, Struct.get('file'));
    const pairs = files.flatMap((file) => {
        const read = () => (grouped[file] ?? []).flatMap(({ staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const));
        return fresh ? read() : fileImports.getOrInsertComputed(file, read);
    });
    const resolutions = pairs.map(([specifier, file]) =>
        isBuiltin(specifier) || (!/^(?:[.#/]|file:)/u.test(specifier) && !Option.exists(Option.fromUndefinedOr(manifestMemo(specifier, file)), (manifest) => follow(manifest) || follow(realpathMemo(manifest))))
            ? Result.fail(undefined)
            : (() => {
                  const resolveTarget = () => Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => manifestMemo(specifier.startsWith('#') ? pathToFileURL(file) : specifier, file) });
                  return fresh ? resolveTarget() : resolvedTargets.getOrInsertComputed(`${file}\0${specifier}`, resolveTarget);
              })(),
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
            const fresh = freshOnDisk();
            const sourcePromises = batchMissing({
                keys: nonEmpty.map(Struct.get('sources')),
                keyOf: (sources) => `${workspaceRoot}\0${sources.join('\0')}`,
                store: fresh ? new Map<string, Promise<string>>() : sourceGroupHashes,
                fetch: (groups) =>
                    hashMultiGlobWithWorkspaceContext(
                        workspaceRoot,
                        groups.map((group) => [...group]),
                    ),
                fallback: '',
            });
            const listingPromises = batchMissing({
                keys: nonEmpty.flatMap(Struct.get('listings')),
                keyOf: (pattern) => `${workspaceRoot}\0${pattern}`,
                store: fresh ? new Map<string, Promise<readonly string[]>>() : listingGlobs,
                fetch: (patterns) => multiGlobWithWorkspaceContext(workspaceRoot, [...patterns]),
                fallback: Array.empty<string>(),
            });
            const precomputed = nonEmpty.map(({ installed, environment, executables = [] }) => {
                const computeInstalled = () => hashObject(installed.map((at) => [at, hashFileMemo(at)]));
                return {
                    installedHash: fresh ? computeInstalled() : installedHashes.getOrInsertComputed(installed.join('\0'), computeInstalled),
                    envHash: hashObject(
                        environment.flatMap((name): readonly (readonly [string, string | null])[] =>
                            name.endsWith('*')
                                ? Array.filterMap(Record.toEntries(env), ([key, value]) => (key.startsWith(name.slice(0, -1)) && Predicate.isString(value) ? Result.succeed([key, value] as const) : Result.failVoid)).toSorted(([left], [right]) => left.localeCompare(right))
                                : [[name, env[name] ?? null] as const],
                        ),
                    ),
                    executables,
                };
            });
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
                                          const resolveExecutable = () => whichModule.default.sync(cmd, { nothrow: true });
                                          const resolved = fresh ? resolveExecutable() : executablePaths.getOrInsertComputed(`${env['PATH'] ?? ''}\0${cmd}`, resolveExecutable);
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

const readOptional = (file: string) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );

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

const spreadTarget = (target: TargetConfiguration): TargetConfiguration => {
    const stated: unknown = target.options;
    const scoped = (target.executor === `${paths.library.name}:run` || target.executor === `${paths.library.name}:clean`) && Predicate.isObject(stated) && (Array.isArray(stated['commands']) || Array.isArray(stated['cacheCommands']));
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
                                            const command = Predicate.hasProperty(entry, 'command') ? entry : { command: entry };
                                            const ownCwd = Predicate.hasProperty(command, 'cwd') && Predicate.isString(command.cwd) ? command.cwd : cwd;
                                            const ownEnv = Predicate.hasProperty(command, 'env') && Predicate.isObject(command.env) ? { ...shared, ...command.env } : shared;
                                            return entry === '...' ? entry : { ...command, ...(ownCwd !== undefined && { cwd: ownCwd }), ...(ownEnv !== undefined && { env: ownEnv }) };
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

const toolTarget = (name: string): Option.Option<{ readonly verb: string; readonly tool: string }> => Option.map(String.indexOf(TOOL_SEPARATOR)(name), (at) => ({ verb: name.slice(0, at), tool: name.slice(at + TOOL_SEPARATOR.length) }));

const toolGlob = (verb: string, except?: string): string =>
    Option.fromUndefinedOr(except).pipe(
        Option.flatMap(toolTarget),
        Option.filter((own) => own.verb === verb),
        Option.match({ onNone: () => `${verb}${TOOL_SEPARATOR}*`, onSome: ({ tool }) => `${verb}${TOOL_SEPARATOR}!(${escapeGlob(tool)})` }),
    );

const describe = ({ description, help }: Described): NonNullable<TargetConfiguration['metadata']> => ({ ...(description !== undefined && { description }), ...(help !== undefined && { help: { command: help, example: { options: { dryRun: true } } } }) });

const emitWarnings = (warnings: readonly string[]) => {
    warnings.forEach((warning) => emitPluginWorkerLog('warn', warning));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const createPlugin = <Options, Encoded>(
    spec: ({ readonly name: string; readonly module?: string } | { readonly name?: string; readonly module: string }) & {
        readonly glob: string;
        readonly options: Schema.Codec<Options, Encoded>;
        readonly technology?: string;
        readonly versionActions?: string | true;
        readonly dependencies?: boolean;
        readonly hooks?: {
            readonly preTasksExecution?: (options: Options, context: Parameters<PreTasksExecution>[1] & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>;
            readonly postTasksExecution?: (options: Options, context: Parameters<PostTasksExecution>[1] & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>;
        };
        readonly nodes: (missed: Array.NonEmptyReadonlyArray<string>, context: PluginContext<Options>) => MaybeAsync<(file: string) => MaybeAsync<NodeResult | undefined>>;
    },
): NxPlugin<Encoded & TargetNames> => {
    const decodeOptions = (raw: unknown) => {
        Schema.decodeUnknownSync(TargetOverrides)(Record.filter(Predicate.isObject(raw) ? raw : {}, (_, key) => key.endsWith('TargetName')));
        return Schema.decodeUnknownSync(spec.options)(raw ?? {});
    };
    const pluginName = spec.name ?? (spec.module === undefined ? '' : paths.readPackageManifest(spec.module).name);
    const versionActions = spec.versionActions === true ? `${pluginName}/version-actions` : spec.versionActions;
    const links = new Map<string, Map<string, readonly RawProjectGraphDependency[]>>();

    const createDependencies: CreateDependencies<Encoded & TargetNames> | undefined =
        spec.dependencies === true
            ? (_, context: CreateDependenciesContext) =>
                  Array.match([...(links.get(context.workspaceRoot)?.values() ?? [])].flat(), {
                      onEmpty: () => Array.empty<RawProjectGraphDependency>(),
                      onNonEmpty: (edges) =>
                          Promise.all([import('@nx/devkit'), import('@nx/devkit/internal')]).then(([{ DependencyType }, { createProjectRootMappingsFromProjectConfigurations }]) => {
                              const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
                              const findNode = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
                              return Array.getSomes(
                                  edges.map((edge) =>
                                      Option.map(Option.all({ source: findNode(edge.source), target: findNode(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                                          edge.type === DependencyType.static && edge.sourceFile !== undefined && context.fileMap.projectFileMap[source]?.some(({ file }) => file === edge.sourceFile) !== true ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                                      ),
                                  ),
                              );
                          }),
                  })
            : undefined;

    const hook =
        <Context>(run: (options: Options, context: Context & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>) =>
        (raw: (Encoded & TargetNames) | undefined, context: Context) =>
            Effect.runPromise(toEffect(run(decodeOptions(raw), { ...context, targetName: (verb, tool) => resolveTargetName(raw, verb, tool) })));
    const preTasksExecution: PreTasksExecution<Encoded & TargetNames> | undefined = spec.hooks?.preTasksExecution === undefined ? undefined : hook<Parameters<PreTasksExecution>[1]>(spec.hooks.preTasksExecution);
    const postTasksExecution: PostTasksExecution<Encoded & TargetNames> | undefined = spec.hooks?.postTasksExecution === undefined ? undefined : hook<Parameters<PostTasksExecution>[1]>(spec.hooks.postTasksExecution);

    return {
        name: pluginName,
        createNodes: [
            spec.glob,
            (files, raw, context) => {
                const { workspaceRoot } = context;
                const rootEdges = links.getOrInsertComputed(workspaceRoot, () => new Map());
                rootEdges.clear();
                return Array.match(files, {
                    onEmpty: () => Promise.resolve(Array.empty<readonly [string, CreateNodesResult]>()),
                    onNonEmpty: () => {
                        const fresh = freshOnDisk();
                        const cachePrefix = join(paths.dataDirectory(workspaceRoot), pluginName.replace(/^@/u, '').replaceAll('/', '-'));
                        const cache = new PluginCache<
                            readonly (StampTrackers & {
                                readonly code: string;
                                readonly stamp: string;
                                readonly result: CreateNodesResult;
                                readonly warnings: readonly string[];
                                readonly edges: readonly RawProjectGraphDependency[];
                            })[]
                        >(`${cachePrefix}.hash`);
                        const envGeneration = getDaemonClientEnvGeneration();
                        const cachedMemory = fresh ? undefined : codeDigests.get(spec.module ?? pluginName);
                        const digestPromise: Promise<{ readonly files: readonly string[]; readonly code: string; readonly writeDigest?: () => void }> =
                            cachedMemory === undefined
                                ? UndefinedOr.match(spec.module, {
                                      onUndefined: () => Promise.resolve({ files: Array.empty<string>(), code: hashArray([pluginName, paths.library.version ?? '']) }),
                                      onDefined: (url) => {
                                          const digestCache = new PluginCache<typeof DigestCache.Encoded>(`${cachePrefix}-digest.hash`);
                                          const manifest = paths.findManifest(url);
                                          const manifestHash = manifest === undefined ? '' : (hashFileMemo(manifest) ?? '');
                                          return Schema.decodeUnknownOption(DigestCache)(digestCache.get(DIGEST_CACHE_KEY)).pipe(
                                              Option.filter((entry) => entry.manifest === manifest && entry.manifestHash === manifestHash && entry.files.every((file, index) => hashFileMemo(file) === entry.hashes[index])),
                                              Option.match({
                                                  onSome: (entry) => Promise.resolve({ files: entry.files, code: entry.code }),
                                                  onNone: () => {
                                                      const owner = UndefinedOr.map(manifest, dirname);
                                                      return Effect.runPromise(
                                                          resolveImports(
                                                              [fileURLToPath(url), ...Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(url).resolve)('#/worker')), import.meta.filename],
                                                              (at) => !realpathMemo(at).split(sep).includes('node_modules') || (owner !== undefined && paths.isContained(relative(owner, at))),
                                                          ),
                                                      ).then((resolved) => {
                                                          const read = Array.dedupe(resolved).filter((at) => !at.endsWith('/**/*'));
                                                          const hashes = read.map(hashFileMemo);
                                                          const code = hashArray([pluginName, paths.library.version ?? '', manifestHash, ...hashes.map((hash) => hash ?? '')]);
                                                          digestCache.set(DIGEST_CACHE_KEY, { files: read, hashes, ...(manifest !== undefined && { manifest }), manifestHash, code });
                                                          return {
                                                              files: read,
                                                              code,
                                                              writeDigest: () => {
                                                                  digestCache.writeToDisk();
                                                              },
                                                          };
                                                      });
                                                  },
                                              }),
                                          );
                                      },
                                  })
                                : Promise.resolve(cachedMemory);
                        const keyFor = (file: string) => hashObject({ file, options: raw ?? {}, workspaceRoot });
                        return digestPromise
                            .then((digest) => {
                                Option.match(
                                    Option.liftPredicate(digest, () => !fresh),
                                    {
                                        onNone: Function.constVoid,
                                        onSome: ({ files: read, code }) => codeDigests.set(spec.module ?? pluginName, { files: read, code }),
                                    },
                                );
                                const current = fresh ? digest.files.every((file) => UndefinedOr.map(UndefinedOr.liftThrowable((at: string) => statSync(at))(file), ({ mtimeMs }) => Math.floor(mtimeMs) <= loadTime) ?? false) : true;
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
                                            Option.fromUndefinedOr(digest.writeDigest).pipe(
                                                Option.filter(() => getDaemonClientEnvGeneration() === envGeneration),
                                                Option.match({
                                                    onNone: Function.constVoid,
                                                    onSome: (write) => write(),
                                                }),
                                            );
                                            return hitResults;
                                        },
                                        onNonEmpty: (missed) =>
                                            Effect.gen(function* () {
                                                const options = decodeOptions(raw);
                                                const [
                                                    { AggregateCreateNodesError, detectPackageManager, getPackageManagerCommand },
                                                    { buildPackageJsonPatterns, buildPackageJsonWorkspacesMatcher, getNamedInputs, interpolate, mergeTargetConfigurations, parseExecutor, quoteShellArg, readModulePackageJson },
                                                    { coerceToError },
                                                    workspaceInputs,
                                                    workspacePlatform,
                                                ] = yield* Effect.promise(() => Promise.all([import('@nx/devkit'), import('@nx/devkit/internal'), import('nx/src/project-graph/error-types'), import('#/workspace/inputs'), import('#/workspace/platform')]));
                                                const quoteCommand = (command: unknown): unknown => {
                                                    const words = Array.isArray(command) && command.every(Predicate.isString) ? command.map(quoteShellArg).join(' ') : command;
                                                    return Predicate.hasProperty(words, 'command') ? Struct.evolve(words, { command: quoteCommand }) : words;
                                                };
                                                const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });
                                                const stamp = hashArray(paths.WORKSPACE_MANIFESTS.map((at) => hashFileMemo(join(workspaceRoot, at)) ?? ''));
                                                const workspace = Option.fromUndefinedOr(workspaceMatchers.get(workspaceRoot)).pipe(
                                                    Option.filter((cached) => env['VITEST'] !== 'true' && cached.stamp === stamp),
                                                    Option.getOrElse(() => ({ stamp, match: buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file)))) })),
                                                );
                                                workspaceMatchers.set(workspaceRoot, workspace);
                                                const isProject = (root: string) => {
                                                    const dir = paths.normalizeRoot(root);
                                                    return existsSync(join(workspaceRoot, dir, 'project.json')) || (workspace.match(posix.join(dir, 'package.json')) && existsSync(join(workspaceRoot, dir, 'package.json')));
                                                };
                                                const declaredNames = new Map<string, Option.Option<string>>();
                                                const readExec = Function.memoize(() => {
                                                    const pm = detectPackageManager(workspaceRoot);
                                                    return EXEC_BY_PM[pm] ?? getPackageManagerCommand(pm, workspaceRoot).exec;
                                                });
                                                const readJson = <A>(file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.liftThrowable(readJsonFile)(isAbsolute(file) ? file : join(workspaceRoot, file)).pipe(Option.flatMap(Schema.decodeUnknownOption(schema)));
                                                const readDeclaredProjectName = (root: string): Option.Option<string> => {
                                                    const dir = paths.normalizeRoot(root);
                                                    return declaredNames.getOrInsertComputed(dir, () =>
                                                        readJson(posix.join(dir, 'project.json'), ProjectName).pipe(
                                                            Option.map(Struct.get('name')),
                                                            Option.orElse(() => readJson(posix.join(dir, 'package.json'), PackageName).pipe(Option.map((decoded) => ('nx' in decoded ? decoded.nx.name : decoded.name)))),
                                                        ),
                                                    );
                                                };
                                                const readProjectName = (root: string, fallback?: string): string => {
                                                    const dir = paths.normalizeRoot(root);
                                                    return Option.getOrElse(readDeclaredProjectName(dir), () => fallback ?? (dir === '.' ? basename(workspaceRoot) : posix.basename(dir)));
                                                };
                                                const inputOf = (root: string) => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default');
                                                const pluginContext: PluginContext<Options> = {
                                                    ...context,
                                                    options,
                                                    configFiles: files,
                                                    pluginName,
                                                    exec: () => readExec(context),
                                                    executor: (name) => `${pluginName}:${name}`,
                                                    nxExecutor: (name) => `${paths.library.name}:${name}`,
                                                    targetName: (verb, tool) => resolveTargetName(raw, verb, tool),
                                                    targetGlob: (verb) => `${resolveTargetName(raw, verb)}{,${TOOL_SEPARATOR}*}`,
                                                    toolTarget,
                                                    toolGlob,
                                                    isProject,
                                                    input: inputOf,
                                                    relativize: (absolutePath) => paths.relativize(workspaceRoot, absolutePath),
                                                    readJson,
                                                    readDeclaredProjectName,
                                                    readProjectName,
                                                    readDeclaredTargets: (root) => {
                                                        const dir = paths.normalizeRoot(root);
                                                        return {
                                                            ...Option.match(readJson(posix.join(dir, 'package.json'), PackageTargets), { onNone: Record.empty, onSome: ({ nx }) => nx.targets }),
                                                            ...Option.match(readJson(posix.join(dir, 'project.json'), DeclaredTargets), { onNone: Record.empty, onSome: Struct.get('targets') }),
                                                        };
                                                    },
                                                    resolveOutput: (template, root, projectName) => {
                                                        const dir = paths.normalizeRoot(root);
                                                        const interpolated = interpolate(normalizePath(template).replaceAll(/^\/+|\/+$/gu, ''), { workspaceRoot: '.', projectRoot: dir, projectName: projectName ?? readProjectName(dir) });
                                                        return posix.normalize(normalizePath(interpolated)).replaceAll(/^\/+|\/+$/gu, '') || '.';
                                                    },
                                                    unregistered: (root, extraSources = []) => {
                                                        const dir = paths.normalizeRoot(root);
                                                        return { sources: Array.dedupe([...PROJECT_MANIFESTS.map((name) => escapeGlob(posix.join(dir, name))), ...paths.WORKSPACE_MANIFESTS, ...extraSources]) };
                                                    },
                                                    glob: (globs, exclude) => Effect.tryPromise({ try: () => multiGlobWithWorkspaceContext(workspaceRoot, [...globs], exclude === undefined ? undefined : [...exclude]), catch: (cause) => new Cause.UnknownError(cause, `workspace glob ${globs.join(' ')}`) }),
                                                    joinInputs: workspaceInputs.Inputs.join,
                                                    platformInput: workspaceInputs.Inputs.platform(context.nxJsonConfiguration.namedInputs),
                                                    pack: (root, { name, outputPath, dependsOn, metadata }) => ({
                                                        verb: 'pack',
                                                        release: true,
                                                        target: {
                                                            executor: `${paths.library.name}:package`,
                                                            cache: true,
                                                            dependsOn: [...dependsOn],
                                                            inputs: [inputOf(root), `^${inputOf(root)}`, { dependentTasksOutputFiles: '**/*' }],
                                                            outputs: [paths.fileset(posix.join(outputPath, name))],
                                                            options: { outputPath, name },
                                                            metadata,
                                                        },
                                                    }),
                                                    install: ({ dependsOn, ...row }) => ({ verb: 'install', target: { executor: `${pluginName}:install`, dependsOn: [...dependsOn], inputs: [{ dependentTasksOutputFiles: '**/*' }], parallelism: false, ...row } }),
                                                    publish: (row) => ({
                                                        ...Struct.pick(row, ['technology']),
                                                        name: RELEASE_PUBLISH,
                                                        target: {
                                                            executor: row.executor ?? `${paths.library.name}:release-publish`,
                                                            ...(row.dependsOn !== undefined && { dependsOn: [...row.dependsOn] }),
                                                            ...(row.files !== undefined && { inputs: row.files.map((glob) => ({ dependentTasksOutputFiles: glob })) }),
                                                            options: row.options,
                                                            metadata: describe(row),
                                                        },
                                                    }),
                                                    upgrade: (tool, row) => ({
                                                        ...Struct.pick(row, ['technology']),
                                                        verb: 'upgrade',
                                                        tool,
                                                        target: {
                                                            executor: `${paths.library.name}:upgrade`,
                                                            ...(row.dependsOn !== undefined && { dependsOn: [...row.dependsOn] }),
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
                                                            ...(row.standalone === true && { standalone: true }),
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
                                                                const [baseOptions, ownOptions] = [Predicate.isObject(earlier.options) ? earlier.options : {}, Predicate.isObject(target.options) ? target.options : {}];
                                                                const configured = { ...earlier.configurations, ...target.configurations };
                                                                const technologies = Array.dedupe([...(earlier.metadata?.technologies ?? []), ...(target.metadata?.technologies ?? [])]);
                                                                return {
                                                                    ...combined,
                                                                    ...(technologies.length > 0 && { metadata: { ...combined.metadata, technologies } }),
                                                                    ...(earlier.executor !== undefined &&
                                                                        earlier.executor === target.executor && {
                                                                            ...((earlier.parallelism === false || target.parallelism === false) && { parallelism: false }),
                                                                            ...(earlier.dependsOn !== undefined || target.dependsOn !== undefined ? { dependsOn: Array.dedupe([...(earlier.dependsOn ?? []), ...(target.dependsOn ?? [])]) } : {}),
                                                                            ...(earlier.syncGenerators !== undefined || target.syncGenerators !== undefined ? { syncGenerators: Array.dedupe([...(earlier.syncGenerators ?? []), ...(target.syncGenerators ?? [])]) } : {}),
                                                                            ...(earlier.inputs !== undefined || target.inputs !== undefined ? { inputs: Array.dedupe([...(earlier.inputs ?? []), ...(target.inputs ?? [])]) } : {}),
                                                                            options: { ...baseOptions, ...ownOptions, ...joinLists(baseOptions, ownOptions) },
                                                                            ...(Struct.keys(configured).length > 0 && {
                                                                                configurations: Record.map(configured, (_, configuration) => {
                                                                                    const earlierConfiguration: unknown = earlier.configurations?.[configuration];
                                                                                    const targetConfiguration: unknown = target.configurations?.[configuration];
                                                                                    const [before, after] = [Predicate.isObject(earlierConfiguration) ? earlierConfiguration : {}, Predicate.isObject(targetConfiguration) ? targetConfiguration : {}];
                                                                                    return { ...before, ...after, ...joinLists({ ...baseOptions, ...Record.filter(before, Predicate.isNotNullish) }, { ...ownOptions, ...Record.filter(after, Predicate.isNotNullish) }, [before, after]) };
                                                                                }),
                                                                            }),
                                                                        }),
                                                                };
                                                            },
                                                        }),
                                                    }));
                                                    const platforms = Schema.decodeUnknownOption(Platforms)(metadata?.['platforms']).pipe(
                                                        Option.map((held) => Array.sort(Array.dedupe(held.filter(Schema.is(workspacePlatform.Platform))), Order.String)),
                                                        Option.filter((held) => held.length < workspacePlatform.Platform.literals.length),
                                                    );
                                                    const described: NonNullable<ProjectConfiguration['metadata']> = { ...Struct.omit(metadata ?? {}, ['platforms']), ...Option.match(platforms, { onNone: () => ({}), onSome: (held) => ({ platforms: held }) }) };
                                                    const rest = { ...Struct.omit(project, ['targets', 'clean', 'release', 'metadata']), ...(Struct.keys(described).length > 0 && { metadata: described }) };
                                                    const declared = Record.map(merged, (target): TargetConfiguration => {
                                                        const states = [target.options, ...Record.values<string, unknown>(target.configurations ?? {})].flatMap((held) => Option.toArray(Schema.decodeUnknownOption(StatedOutputs)(held)));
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
                                                            ...(releaseTargets.length > 0 && { [resolveTargetName(raw, 'attach')]: { executor: `${paths.library.name}:attach`, dependsOn: extendDependencies(releaseTargets), inputs: ['...', { dependentTasksOutputFiles: '**/*' }], configurations: { release: {} } } }),
                                                            ...((Record.values(declared).some(({ outputs }) => outputs !== undefined && outputs.length > 0) || clean !== undefined) && {
                                                                [resolveTargetName(raw, 'clean')]: spreadTarget({
                                                                    executor: `${paths.library.name}:clean`,
                                                                    ...(cleaned.dependsOn !== undefined && { dependsOn: cleaned.dependsOn }),
                                                                    ...(cleaned.parallelism !== undefined && { parallelism: cleaned.parallelism }),
                                                                    ...(Struct.keys(cleanOptions).length > 0 && { options: cleanOptions }),
                                                                    ...(configurations !== undefined && { configurations }),
                                                                    ...(cleaned.metadata !== undefined && { metadata: cleaned.metadata }),
                                                                }),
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
                                                        executors: Record.values(combined).flatMap(({ executor }) => Array.fromNullishOr(executor)),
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
                                                            ? Array.empty<string>()
                                                            : yield* Option.fromUndefinedOr(closures.get(executor)).pipe(
                                                                  Option.filter((prior) => prior.files.length > 0 && hashArray(prior.files.map((at) => hashFileMemo(at) ?? '')) === prior.stamp),
                                                                  Option.match({
                                                                      onSome: (prior) => Effect.succeed(prior.modules),
                                                                      onNone: Effect.fnUntraced(function* () {
                                                                          const [provider, name] = parseExecutor(executor);
                                                                          const folder = Option.liftThrowable(readModulePackageJson)(provider, [workspaceRoot]).pipe(
                                                                              Option.filter(({ path }) => Predicate.and(paths.isWorkspacePath, isProject)(paths.relativize(workspaceRoot, dirname(path)))),
                                                                              Option.flatMapNullishOr(({ path, packageJson }) => (packageJson.executors === undefined ? undefined : join(dirname(path), packageJson.executors))),
                                                                              Option.flatMapNullishOr((at) => {
                                                                                  const entry = readJsonFile<ExecutorsJson>(at).executors?.[name];
                                                                                  return entry === undefined || Predicate.isString(entry) ? undefined : dirname(join(dirname(at), entry.schema));
                                                                              }),
                                                                          );
                                                                          const computed = yield* Option.match(folder, {
                                                                              onNone: () => Effect.succeed({ files: Array.empty<string>(), stamp: '', modules: Array.empty<string>() }),
                                                                              onSome: (at) =>
                                                                                  resolveImports(
                                                                                      readdirSync(at, { recursive: true, withFileTypes: true })
                                                                                          .filter((entry) => entry.isFile())
                                                                                          .map((entry) => join(entry.parentPath, entry.name)),
                                                                                      (file) => paths.isWorkspacePath(relative(workspaceRoot, file)),
                                                                                  ).pipe(
                                                                                      Effect.map((closure) => {
                                                                                          const read = closure.filter((file) => !file.endsWith('/**/*'));
                                                                                          return {
                                                                                              files: read,
                                                                                              stamp: hashArray(read.map((file) => hashFileMemo(file) ?? '')),
                                                                                              modules: Array.dedupe([join(at, '**/*'), ...closure.filter((file) => !paths.isContained(relative(at, file)))].map((file) => paths.relativize(workspaceRoot, file))),
                                                                                          };
                                                                                      }),
                                                                                  ),
                                                                          });
                                                                          closures.set(executor, computed);
                                                                          return computed.modules;
                                                                      }),
                                                                  }),
                                                              );
                                                        return [executor, executorModules] as const;
                                                    }),
                                                    { concurrency: 'unbounded' },
                                                );
                                                const modules = new Map<string | undefined, readonly string[]>(resolvedModules);
                                                const projects = Array.groupBy(
                                                    shaped.map(({ file, root, rest, combined, executors, suppressed, release, hasRelease }) => {
                                                        const finalized = Record.map(combined, (row: TargetConfiguration, name): TargetConfiguration => {
                                                            const quoted = row.executor === 'nx:run-commands' ? Struct.evolve(row, { options: quoteCommands, configurations: (held = {}) => Record.map(held, quoteCommands) }) : row;
                                                            const moduleInputs = (modules.get(quoted.executor) ?? []).map((at) => posix.join('{workspaceRoot}', at));
                                                            const baseInputs = quoted.inputs === undefined || (quoted.executor ?? quoted.command) === undefined || quoted.inputs.some(Predicate.hasProperty('externalDependencies')) ? quoted.inputs : [...quoted.inputs, { externalDependencies: [] }];
                                                            const inputs = baseInputs !== undefined || moduleInputs.length > 0 ? [...(baseInputs ?? ['default', '^default']), ...moduleInputs] : undefined;
                                                            const configured = hasRelease && name === RELEASE_PUBLISH ? { ...quoted, configurations: { release: {}, ...quoted.configurations } } : quoted;
                                                            return {
                                                                ...configured,
                                                                ...(inputs !== undefined && { inputs }),
                                                                ...(spec.technology !== undefined && !suppressed.has(name) && configured.metadata?.technologies === undefined && { metadata: { technologies: [spec.technology], ...configured.metadata } }),
                                                            };
                                                        });
                                                        const aggregates = Record.fromEntries(
                                                            Record.collect(
                                                                Array.groupBy(
                                                                    Array.filterMap(Record.toEntries(finalized), ([name, target]) => Option.match(toolTarget(name), { onNone: () => Result.failVoid, onSome: ({ verb }) => Result.succeed({ verb, name, target }) })),
                                                                    Struct.get('verb'),
                                                                ),
                                                                (verb, members) => {
                                                                    const selective = SELECTIVE_VERBS.has(verb);
                                                                    const forwarding = NON_FORWARDING_VERBS.has(verb) ? {} : ({ params: 'forward' } as const);
                                                                    return Array.match(selective ? members.filter(({ target: { metadata } }) => metadata?.['standalone'] !== true) : members, {
                                                                        onEmpty: () => [],
                                                                        onNonEmpty: (items) => [
                                                                            [
                                                                                resolveTargetName(raw, verb),
                                                                                {
                                                                                    executor: 'nx:noop',
                                                                                    dependsOn: selective ? ['...', ...items.map(({ name }) => ({ target: name, ...forwarding }))] : [{ target: toolGlob(verb), ...forwarding }],
                                                                                    inputs: Array.dedupe(['...', ...items.flatMap(({ target: { inputs = ['default', '^default'] } }) => inputs).map((entry) => (Predicate.hasProperty(entry, 'dependentTasksOutputFiles') ? { ...entry, transitive: true } : entry))]),
                                                                                } satisfies TargetConfiguration,
                                                                            ] as const,
                                                                        ],
                                                                    });
                                                                },
                                                            ).flat(),
                                                        );
                                                        const targets = Record.union(aggregates, finalized, (aggregate, own) => mergeTargetConfigurations(own, aggregate));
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
                                                            result: { ...(Struct.keys(configured).length > 0 && { projects: configured }), ...(stated.externalNodes !== undefined && Struct.keys(stated.externalNodes).length > 0 && { externalNodes: { ...stated.externalNodes } }) } satisfies CreateNodesResult,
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
                                                yield* Effect.when(
                                                    Effect.sync(() => {
                                                        digest.writeDigest?.();
                                                    }),
                                                    Effect.sync(() => digest.writeDigest !== undefined && getDaemonClientEnvGeneration() === envGeneration),
                                                );
                                                yield* Effect.when(
                                                    Effect.sync(() => cache.writeToDisk()),
                                                    Effect.sync(() => freshEntries.length > 0 && getDaemonClientEnvGeneration() === envGeneration),
                                                );
                                                const results: CreateNodesResultArray = [...hitResults, ...evaluated.map(({ file, entry }) => [file, entry.result] as const)];
                                                return Array.isReadonlyArrayNonEmpty(errors) ? yield* Effect.die(new AggregateCreateNodesError(errors, results)) : results;
                                            }).pipe(Effect.runPromise),
                                    },
                                ),
                            );
                    },
                });
            },
        ] satisfies CreateNodes<Encoded & TargetNames>,
        ...(createDependencies !== undefined && { createDependencies }),
        ...(preTasksExecution !== undefined && { preTasksExecution }),
        ...(postTasksExecution !== undefined && { postTasksExecution }),
    };
};

type Plugin<Options> = PluginContext<Options>;

const Plugin = Object.assign(createPlugin, { extendDependencies, readOptional });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Plugin };
export type { CleanContribution, ProjectDefinition, TargetRow };
