import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import { basename, dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
    AggregateCreateNodesError,
    type CreateDependencies,
    type CreateDependenciesContext,
    type CreateNodes,
    type CreateNodesContext,
    type CreateNodesResult,
    type CreateNodesResultArray,
    DependencyType,
    detectPackageManager,
    escapeGlob,
    getPackageManagerCommand,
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
import {
    buildPackageJsonPatterns,
    buildPackageJsonWorkspacesMatcher,
    createProjectRootMappingsFromProjectConfigurations,
    emitPluginWorkerLog,
    getDaemonClientEnvGeneration,
    getNamedInputs,
    hashFile,
    hashObject,
    interpolate,
    mergeTargetConfigurations,
    type PackageJson,
    PluginCache,
    parseExecutor,
    quoteShellArg,
    readModulePackageJson,
} from '@nx/devkit/internal';
import { Array, Cause, Clock, Effect, FileSystem, Formatter, Function, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { isOnDaemon } from 'nx/src/daemon/is-on-daemon';
import { findImports } from 'nx/src/native';
import { coerceToError } from 'nx/src/project-graph/error-types';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import type { clean } from '#/executors/clean/executor';
import type { releasePublish } from '#/executors/release-publish/executor';
import type { upgrade } from '#/executors/upgrade/executor';
import type { Runtime } from '#/runtime';
import { Inputs } from '#/workspace/inputs';
import { paths } from '#/workspace/paths';
import { Platform } from '#/workspace/platform';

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
    readonly install: (target: { readonly dependsOn: readonly string[]; readonly metadata: NonNullable<TargetConfiguration['metadata']> }) => TargetRow;
    readonly publish: (target: Described & { readonly dependsOn?: readonly string[]; readonly files?: readonly string[] } & ({ readonly executor?: never; readonly options: (typeof releasePublish)['options']['Encoded'] } | { readonly executor: string; readonly options: object })) => TargetRow;
    readonly upgrade: (tool: string, target: Described & { readonly dependsOn?: readonly string[]; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly options: (typeof upgrade)['options']['Encoded'] }) => TargetRow;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SELECTIVE_VERBS = new Set(['test', 'bench']);
const NON_FORWARDING_VERBS = new Set(['build', 'codegen', 'typegen']);
const RELEASE_PUBLISH = 'nx-release-publish';
const TOOL_SEPARATOR = '--';
const PROJECT_MANIFESTS = ['project.json', 'package.json'] as const;
const SPREAD_OPTION_KEYS = new Set(['commands', 'directories', 'folders', 'patterns', 'cacheCommands', 'cacheFolders', 'cachePatterns']);
const CLEAN_TARGET_FIELDS = ['configurations', 'dependsOn', 'parallelism', 'metadata'] as const;

// --- [MODELS] --------------------------------------------------------------------------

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
const codeDigests = new Map<string, { readonly files: readonly string[]; readonly code: string }>();
const workspaceMatchers = new Map<string, { readonly stamp: string; readonly match: (relativePath: string) => boolean }>();
const executorClosures = new Map<string, Map<string, { readonly files: readonly string[]; readonly stamp: string; readonly modules: readonly string[] }>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const onDaemon = () => env['NX_DAEMON_PROCESS'] === 'true' || isOnDaemon();

const hashFileMemo = (at: string): string | null => (onDaemon() ? hashFile(at) : fileHashes.getOrInsertComputed(at, () => hashFile(at)));

const toEffect = <A>(value: MaybeAsync<A>): Effect.Effect<A, Error> =>
    Effect.isEffect(value)
        ? Effect.flatMap(
              Effect.promise(() => import('#/runtime')),
              ({ Runtime }) => Runtime.provide(value),
          )
        : Effect.promise(() => Promise.resolve(value));

const resolveImports = (files: readonly string[], follow: (at: string) => boolean, seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const daemon = onDaemon();
    const uncached = daemon ? [...files] : files.filter((file) => !fileImports.has(file));
    const scanned = Array.isReadonlyArrayNonEmpty(uncached) ? findImports({ [paths.library.name]: uncached }) : [];
    const grouped = Array.groupBy(scanned, Struct.get('file'));
    const pairs = files.flatMap((file) => {
        const read = () => (grouped[file] ?? []).flatMap(({ staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const));
        return daemon ? read() : fileImports.getOrInsertComputed(file, read);
    });
    const resolutions = pairs.map(([specifier, file]) =>
        isBuiltin(specifier) || (!/^(?:[.#/]|file:)/u.test(specifier) && !Option.exists(Option.fromUndefinedOr(paths.findManifest(specifier, file)), (manifest) => follow(manifest) || follow(UndefinedOr.liftThrowable((at: string) => realpathSync(at))(manifest) ?? manifest)))
            ? Result.fail(undefined)
            : Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => paths.findManifest(specifier.startsWith('#') ? pathToFileURL(file) : specifier, file) }),
    );
    const [modules, unresolved] = Array.partition(resolutions, (entry) => entry);
    const next = Array.dedupe(modules).filter((at) => isAbsolute(at) && follow(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathSync(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? resolveImports(next, follow, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(follow).map((folder) => join(folder, '**/*')), ...rest];
};

const computeStamps = Effect.fnUntraced(function* (workspaceRoot: string, entries: readonly StampTrackers[]) {
    const listings = entries.map((entry) => [...entry.listings]);
    const [sourceHashes, listed] = yield* Effect.promise(() =>
        Promise.all([
            Array.isReadonlyArrayNonEmpty(entries)
                ? hashMultiGlobWithWorkspaceContext(
                      workspaceRoot,
                      entries.map(({ sources }) => [...sources]),
                  )
                : [],
            listings.some((group) => group.length > 0) ? multiGlobWithWorkspaceContext(workspaceRoot, listings.flat()) : [],
        ]),
    );
    const offsets = Array.scan(listings, 0, (total, group) => total + group.length);
    return entries.map(({ installed, environment, executables = [] }, index) => {
        const start = offsets[index] ?? 0;
        return hashArray([
            sourceHashes[index] ?? '',
            hashArray(
                listed
                    .slice(start, offsets[index + 1] ?? start)
                    .flat()
                    .toSorted(),
            ),
            hashObject(installed.map((at) => [at, hashFileMemo(at)])),
            hashObject(
                environment.flatMap((name): readonly (readonly [string, string | null])[] =>
                    name.endsWith('*') ? Array.filterMap(Record.toEntries(env), ([key, value]) => (key.startsWith(name.slice(0, -1)) && Predicate.isString(value) ? Result.succeed([key, value] as const) : Result.failVoid)).toSorted(([left], [right]) => left.localeCompare(right)) : [[name, env[name] ?? null] as const],
                ),
            ),
            ...(executables.length > 0
                ? [
                      hashObject(
                          executables.map((cmd) => {
                              const resolved = which.sync(cmd, { nothrow: true });
                              return [cmd, resolved === null ? null : [resolved, hashFileMemo(resolved)]] as const;
                          }),
                      ),
                  ]
                : []),
        ]);
    });
});

const quoteCommand = (command: unknown): unknown => {
    const words = Array.isArray(command) && command.every(Predicate.isString) ? command.map(quoteShellArg).join(' ') : command;
    return Predicate.hasProperty(words, 'command') ? Struct.evolve(words, { command: quoteCommand }) : words;
};

const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });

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
            ? (_, context: CreateDependenciesContext) => {
                  const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
                  const findNode = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
                  return Array.getSomes(
                      [...(links.get(context.workspaceRoot)?.values() ?? [])]
                          .flat()
                          .map((edge) =>
                              Option.map(Option.all({ source: findNode(edge.source), target: findNode(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                                  edge.type === DependencyType.static && edge.sourceFile !== undefined && context.fileMap.projectFileMap[source]?.some(({ file }) => file === edge.sourceFile) !== true ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                              ),
                          ),
                  );
              }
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
            (files, raw, context) =>
                Effect.gen(function* () {
                    const { workspaceRoot } = context;
                    const rootEdges = links.getOrInsertComputed(workspaceRoot, () => new Map());
                    rootEdges.clear();
                    if (!Array.isReadonlyArrayNonEmpty(files)) {
                        return Array.empty<readonly [string, CreateNodesResult]>();
                    }
                    const options = decodeOptions(raw);
                    const digest = codeDigests.getOrInsertComputed(spec.module ?? pluginName, () =>
                        UndefinedOr.match(spec.module, {
                            onUndefined: () => ({ files: Array.empty<string>(), code: hashArray([pluginName, paths.library.version ?? '']) }),
                            onDefined: (url) => {
                                const manifest = paths.findManifest(url);
                                const owner = UndefinedOr.map(manifest, dirname);
                                const read = Array.dedupe(
                                    resolveImports(
                                        [fileURLToPath(url), ...Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(url).resolve)('#/worker')), import.meta.filename],
                                        (at) => !(UndefinedOr.liftThrowable((file: string) => realpathSync(file))(at) ?? at).split(sep).includes('node_modules') || (owner !== undefined && paths.isContained(relative(owner, at))),
                                    ),
                                ).filter((at) => !at.endsWith('/**/*'));
                                return { files: read, code: hashArray([pluginName, paths.library.version ?? '', manifest === undefined ? '' : (hashFileMemo(manifest) ?? ''), ...read.map((file) => hashFileMemo(file) ?? '')]) };
                            },
                        }),
                    );
                    const current = !onDaemon() || digest.files.every((file) => UndefinedOr.map(UndefinedOr.liftThrowable((at: string) => statSync(at))(file), ({ mtimeMs }) => Math.floor(mtimeMs) <= loadTime) ?? false);
                    const cache = new PluginCache<readonly (StampTrackers & { readonly code: string; readonly stamp: string; readonly result: CreateNodesResult; readonly warnings: readonly string[]; readonly edges: readonly RawProjectGraphDependency[] })[]>(
                        join(paths.dataDirectory(workspaceRoot), `${pluginName.replace(/^@/u, '').replaceAll('/', '-')}.hash`),
                    );
                    const envGeneration = getDaemonClientEnvGeneration();
                    const keyFor = (file: string) => hashObject({ file, options: raw ?? {}, workspaceRoot });
                    const candidates = current ? files.flatMap((file) => Array.fromNullishOr((cache.get(keyFor(file)) ?? []).find((row) => row.code === digest.code)).map((entry) => ({ file, entry }))) : [];
                    const stamps = yield* computeStamps(workspaceRoot, candidates.map(Struct.get('entry')));
                    const hits = new Map(candidates.flatMap(({ file, entry }, index) => (entry.stamp === stamps[index] ? [[file, entry] as const] : [])));
                    hits.forEach((entry, file) => {
                        emitWarnings(entry.warnings);
                        rootEdges.set(file, entry.edges);
                    });
                    const hitResults: CreateNodesResultArray = hits
                        .entries()
                        .map(([file, { result }]) => [file, result] as const)
                        .toArray();
                    const missed = files.filter((file) => !hits.has(file));
                    if (!Array.isReadonlyArrayNonEmpty(missed)) {
                        return hitResults;
                    }
                    const stamp = hashArray(paths.WORKSPACE_MANIFESTS.map((at) => hashFileMemo(join(workspaceRoot, at)) ?? ''));
                    const workspace = Option.fromUndefinedOr(workspaceMatchers.get(workspaceRoot)).pipe(
                        Option.filter((cached) => cached.stamp === stamp),
                        Option.getOrElse(() => ({ stamp, match: buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file)))) })),
                    );
                    workspaceMatchers.set(workspaceRoot, workspace);
                    const isProject = (root: string) => {
                        const dir = paths.normalizeRoot(root);
                        return existsSync(join(workspaceRoot, dir, 'project.json')) || (workspace.match(posix.join(dir, 'package.json')) && existsSync(join(workspaceRoot, dir, 'package.json')));
                    };
                    const declaredNames = new Map<string, Option.Option<string>>();
                    const readExec = Function.memoize(() => getPackageManagerCommand(detectPackageManager(workspaceRoot), workspaceRoot).exec);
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
                            return { ...Option.match(readJson(posix.join(dir, 'package.json'), PackageTargets), { onNone: Record.empty, onSome: ({ nx }) => nx.targets }), ...Option.match(readJson(posix.join(dir, 'project.json'), DeclaredTargets), { onNone: Record.empty, onSome: Struct.get('targets') }) };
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
                        joinInputs: Inputs.join,
                        platformInput: Inputs.platform(context.nxJsonConfiguration.namedInputs),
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
                        install: ({ dependsOn, metadata }) => ({ verb: 'install', target: { executor: `${pluginName}:install`, dependsOn: [...dependsOn], inputs: [{ dependentTasksOutputFiles: '**/*' }], parallelism: false, metadata } }),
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
                    const shaped = readings.flatMap(({ file, stated }) =>
                        Record.toEntries(stated.projects ?? {}).map(([root, project]) => {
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
                                Option.map((held) => Array.sort(Array.dedupe(held.filter(Schema.is(Platform))), Order.String)),
                                Option.filter((held) => held.length < Platform.literals.length),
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
                        }),
                    );
                    const closures = executorClosures.getOrInsertComputed(workspaceRoot, () => new Map());
                    const modules = new Map<string | undefined, readonly string[]>(
                        Array.dedupe(shaped.flatMap(Struct.get('executors'))).map((executor) => [
                            executor,
                            executor.startsWith('nx:')
                                ? Array.empty<string>()
                                : Option.fromUndefinedOr(closures.get(executor)).pipe(
                                      Option.filter((prior) => prior.files.length > 0 && hashArray(prior.files.map((at) => hashFileMemo(at) ?? '')) === prior.stamp),
                                      Option.getOrElse(() => {
                                          const [provider, name] = parseExecutor(executor);
                                          const computed = Option.liftThrowable(readModulePackageJson)(provider, [workspaceRoot]).pipe(
                                              Option.filter(({ path }) => Predicate.and(paths.isWorkspacePath, isProject)(paths.relativize(workspaceRoot, dirname(path)))),
                                              Option.flatMapNullishOr(({ path, packageJson }) => (packageJson.executors === undefined ? undefined : join(dirname(path), packageJson.executors))),
                                              Option.flatMapNullishOr((at) => {
                                                  const entry = readJsonFile<ExecutorsJson>(at).executors?.[name];
                                                  return entry === undefined || Predicate.isString(entry) ? undefined : dirname(join(dirname(at), entry.schema));
                                              }),
                                              Option.match({
                                                  onNone: () => ({ files: Array.empty<string>(), stamp: '', modules: Array.empty<string>() }),
                                                  onSome: (folder) => {
                                                      const closure = resolveImports(
                                                          readdirSync(folder, { recursive: true, withFileTypes: true })
                                                              .filter((entry) => entry.isFile())
                                                              .map((entry) => join(entry.parentPath, entry.name)),
                                                          (at) => paths.isWorkspacePath(relative(workspaceRoot, at)),
                                                      );
                                                      const read = closure.filter((at) => !at.endsWith('/**/*'));
                                                      return { files: read, stamp: hashArray(read.map((at) => hashFileMemo(at) ?? '')), modules: Array.dedupe([join(folder, '**/*'), ...closure.filter((at) => !paths.isContained(relative(folder, at)))].map((at) => paths.relativize(workspaceRoot, at))) };
                                                  },
                                              }),
                                          );
                                          closures.set(executor, computed);
                                          return computed;
                                      }),
                                  ).modules,
                        ]),
                    );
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
                    const fresh = evaluated.filter(({ cacheable }) => current && cacheable);
                    const freshStamps = yield* computeStamps(workspaceRoot, fresh.map(Struct.get('entry')));
                    fresh.forEach(({ file, entry }, index) => {
                        cache.set(keyFor(file), [{ code: digest.code, stamp: freshStamps[index] ?? '', ...entry }]);
                    });
                    yield* Effect.when(
                        Effect.sync(() => cache.writeToDisk()),
                        Effect.sync(() => fresh.length > 0 && getDaemonClientEnvGeneration() === envGeneration),
                    );
                    const results: CreateNodesResultArray = [...hitResults, ...evaluated.map(({ file, entry }) => [file, entry.result] as const)];
                    return Array.isReadonlyArrayNonEmpty(errors) ? yield* Effect.die(new AggregateCreateNodesError(errors, results)) : results;
                }).pipe(Effect.runPromise),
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
