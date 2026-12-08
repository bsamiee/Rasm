import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import { basename, dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import {
    AggregateCreateNodesError,
    type CreateDependencies,
    type CreateDependenciesContext,
    type CreateNodes,
    type CreateNodesContext,
    type CreateNodesResult,
    type CreateNodesResultArray,
    createNodesFromFiles,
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
import { Array, Cause, Clock, Effect, Function, Option, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { findImports } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import { paths } from '#/paths';
import type { runtime } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type MaybeAsync<A> = A | Promise<A> | Effect.Effect<A, Error | readonly Error[], runtime['Services']>;

type CleanCommand = Array.NonEmptyReadonlyArray<string> | { readonly command: Array.NonEmptyReadonlyArray<string>; readonly cwd?: string; readonly env?: Record.ReadonlyRecord<string, string> };

interface CleanContribution {
    readonly commands?: readonly CleanCommand[];
    readonly cwd?: string;
    readonly folders?: readonly { readonly variable: string; readonly home?: string }[];
    readonly patterns?: readonly string[];
    readonly cacheCommands?: readonly CleanCommand[];
    readonly cacheFolders?: readonly { readonly variable: string; readonly home?: string }[];
    readonly cachePatterns?: readonly string[];
    readonly configurations?: TargetConfiguration['configurations'];
    readonly dependsOn?: TargetConfiguration['dependsOn'];
    readonly parallelism?: boolean;
    readonly metadata?: TargetConfiguration['metadata'];
}

type TargetRow = ({ readonly name: string; readonly verb?: never; readonly tool?: never } | { readonly name?: never; readonly verb: string; readonly tool?: string }) & {
    readonly target: TargetConfiguration;
    readonly release?: boolean;
    readonly technology?: string | null;
    readonly standalone?: boolean;
    readonly merge?: boolean;
};

interface ProjectDefinition extends Omit<ProjectConfiguration, 'root' | 'targets'> {
    readonly targets?: Record.ReadonlyRecord<string, TargetConfiguration> | readonly TargetRow[];
    readonly clean?: CleanContribution;
}

interface StampTrackers {
    readonly sources: readonly string[];
    readonly listings: readonly string[];
    readonly installed: readonly string[];
    readonly environment: readonly string[];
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
    readonly exec: string;
    readonly executor: (name: string) => string;
    readonly nxExecutor: (name: string) => string;
    readonly targetName: (verb: string, tool?: string) => string;
    readonly isProject: (root: string) => boolean;
    readonly isContained: (relativePath: string) => boolean;
    readonly ancestors: (at: string) => readonly string[];
    readonly input: (root: string) => 'production' | 'default';
    readonly relativize: (absolutePath: string) => string;
    readonly readJson: <A>(file: string, schema: Schema.Decoder<A, never>) => Option.Option<A>;
    readonly readDeclaredProjectName: (root: string) => Option.Option<string>;
    readonly readProjectName: (root: string, fallback?: string) => string;
    readonly resolveOutput: (template: string, root: string, projectName?: string) => string;
    readonly unregistered: (root: string, extraSources?: readonly string[]) => NodeResult;
    readonly multiGlob: (globs: readonly string[], exclude?: readonly string[]) => Promise<readonly (readonly string[])[]>;
    readonly glob: (globs: readonly string[], exclude?: readonly string[]) => Effect.Effect<readonly (readonly string[])[], Cause.UnknownError>;
    readonly platformInput: typeof PLATFORM_INPUT;
}

type PluginSpec<Options, Prepared = undefined> = ({ readonly name: string; readonly module?: string } | { readonly name?: string; readonly module: string }) & {
    readonly glob: string;
    readonly technology?: string;
    readonly versionActions?: string | true;
    readonly dependencies?: boolean;
    readonly hooks?: {
        readonly preTasksExecution?: (options: Options, context: Parameters<PreTasksExecution>[1]) => MaybeAsync<void>;
        readonly postTasksExecution?: (options: Options, context: Parameters<PostTasksExecution>[1]) => MaybeAsync<void>;
    };
} & (
        | {
              readonly prepare: (missed: Array.NonEmptyReadonlyArray<string>, context: PluginContext<Options>) => MaybeAsync<Prepared>;
              readonly nodes: (file: string, context: PluginContext<Options>, prepared: Prepared) => MaybeAsync<NodeResult | undefined>;
          }
        | {
              readonly prepare?: undefined;
              readonly nodes: (file: string, context: PluginContext<Options>) => MaybeAsync<NodeResult | undefined>;
          }
    );

interface CacheEntry extends StampTrackers {
    readonly code: string;
    readonly stamp: string;
    readonly result: CreateNodesResult;
    readonly warnings: readonly string[];
    readonly edges: readonly RawProjectGraphDependency[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SELECTIVE_VERBS = new Set(['test', 'bench']);
const SPREAD_OPTION_KEYS = new Set(['commands', 'directories', 'folders', 'patterns', 'cacheCommands', 'cacheFolders', 'cachePatterns']);
const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class ProjectName extends Schema.Opaque<ProjectName>()(Schema.Struct({ name: Schema.NonEmptyString })) {}

const PackageName = Schema.Union([Schema.Struct({ nx: ProjectName }), ProjectName]);

// --- [SERVICES] ------------------------------------------------------------------------

const loadTime = Clock.Clock.defaultValue().currentTimeMillisUnsafe();
const codeDigests = new Map<string, { readonly files: readonly string[]; readonly code: string }>();
const workspaceMatchers = new Map<string, { readonly stamp: string; readonly match: (relativePath: string) => boolean }>();
const executorClosures = new Map<string, { readonly files: readonly string[]; readonly stamp: string; readonly modules: readonly string[] }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveMaybeAsync = <A>(value: MaybeAsync<A>): Promise<A> => (Effect.isEffect(value) ? import('#/runtime').then(({ runtime }) => runtime(value)) : Promise.resolve(value));

const resolveImports = (files: readonly string[], follow: (at: string) => boolean, seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const resolutions = findImports({ [paths.library.name]: [...files] })
        .flatMap(({ file, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const))
        .map(([specifier, file]) =>
            isBuiltin(specifier) || (!/^(?:[.#/]|file:)/u.test(specifier) && !Option.exists(Option.fromUndefinedOr(paths.findManifest(specifier, file)), (manifest) => follow(manifest) || follow(UndefinedOr.liftThrowable((at: string) => realpathSync(at))(manifest) ?? manifest)))
                ? Result.fail(undefined)
                : Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => paths.findManifest(specifier, file) }),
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
    return entries.map(({ installed, environment }, index) => {
        const start = offsets[index] ?? 0;
        return hashArray([
            sourceHashes[index] ?? '',
            hashArray(
                listed
                    .slice(start, offsets[index + 1] ?? start)
                    .flat()
                    .toSorted(),
            ),
            hashObject(installed.map((at) => [at, hashFile(at)])),
            hashObject(
                environment.flatMap((name): readonly (readonly [string, string | null])[] =>
                    name.endsWith('*') ? Array.filterMap(Record.toEntries(env), ([key, value]) => (key.startsWith(name.slice(0, -1)) && Predicate.isString(value) ? Result.succeed([key, value] as const) : Result.failVoid)).toSorted(([left], [right]) => left.localeCompare(right)) : [[name, env[name] ?? null] as const],
                ),
            ),
        ]);
    });
});

const quoteCommand = (command: unknown): unknown => {
    const words = Array.isArray(command) && command.every(Predicate.isString) ? command.map(quoteShellArg).join(' ') : command;
    return Predicate.hasProperty(words, 'command') ? Struct.evolve(words, { command: quoteCommand }) : words;
};

const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });

const withSpread = <A>(items: readonly A[]): (A | '...')[] => (items[0] === '...' ? [...items] : ['...', ...items]);

const resolveTargetName = (options: unknown, verb: string, tool?: string): string => {
    const key = tool === undefined ? verb : `${verb}-${tool}`;
    const candidate = Predicate.isObject(options) ? options[`${String.camelCase(key)}TargetName`] : undefined;
    const fallback = tool === undefined ? verb : `${verb}--${tool}`;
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
                            ? withSpread(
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
        ...(target.dependsOn !== undefined && { dependsOn: withSpread(target.dependsOn) }),
        ...(target.inputs !== undefined && { inputs: withSpread(target.inputs) }),
        ...(target.outputs !== undefined && { outputs: withSpread(target.outputs) }),
        ...(options !== undefined && { options }),
    };
};

const emitWarnings = (warnings: readonly string[]) => {
    warnings.forEach((warning) => emitPluginWorkerLog('warn', warning));
};

const buildPlugin = <Options, Prepared>(spec: PluginSpec<Options, Prepared>, decodeOptions: (raw: Options | undefined) => Options): NxPlugin<Options> => {
    const pluginName = spec.name ?? (spec.module === undefined ? '' : paths.readPackageManifest(spec.module).name);
    const versionActions = spec.versionActions === true ? `${pluginName}/version-actions` : spec.versionActions;
    const links = new Map<string, Map<string, readonly RawProjectGraphDependency[]>>();

    const createDependencies: CreateDependencies<Options> | undefined =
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

    const preTasksExecution: PreTasksExecution<Options> | undefined = spec.hooks?.preTasksExecution === undefined ? undefined : (raw, context) => resolveMaybeAsync(spec.hooks?.preTasksExecution?.(decodeOptions(raw), context));
    const postTasksExecution: PostTasksExecution<Options> | undefined = spec.hooks?.postTasksExecution === undefined ? undefined : (raw, context) => resolveMaybeAsync(spec.hooks?.postTasksExecution?.(decodeOptions(raw), context));

    return {
        name: pluginName,
        createNodes: [
            spec.glob,
            Effect.fnUntraced(
                function* (files: readonly string[], raw: Options | undefined, context: CreateNodesContext) {
                    const { workspaceRoot } = context;
                    const options = decodeOptions(raw);
                    return yield* Array.match(files, {
                        onEmpty: () =>
                            Effect.sync((): CreateNodesResultArray => {
                                links.get(workspaceRoot)?.clear();
                                return [];
                            }),
                        onNonEmpty: Effect.fnUntraced(function* (present) {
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
                                        return { files: read, code: hashArray([pluginName, paths.library.version ?? '', manifest === undefined ? '' : (hashFile(manifest) ?? ''), ...read.map((file) => hashFile(file) ?? '')]) };
                                    },
                                }),
                            );
                            const current = digest.files.every((file) => UndefinedOr.map(UndefinedOr.liftThrowable((at: string) => statSync(at))(file), ({ mtimeMs }) => Math.floor(mtimeMs) <= loadTime) ?? false);
                            const cache = new PluginCache<readonly CacheEntry[]>(join(workspaceDataDirectoryForWorkspace(workspaceRoot), `${pluginName.replace(/^@/u, '').replaceAll('/', '-')}.hash`));
                            const envGeneration = getDaemonClientEnvGeneration();
                            const keyFor = (file: string) => hashObject({ file, options, workspaceRoot });
                            const fresh: (Omit<CacheEntry, 'code' | 'stamp'> & { readonly file: string })[] = [];
                            const candidates = current
                                ? present.flatMap((file) => {
                                      const entry = (cache.get(keyFor(file)) ?? []).find((row) => row.code === digest.code);
                                      return entry === undefined ? [] : [{ file, entry }];
                                  })
                                : [];
                            const stamps = yield* computeStamps(workspaceRoot, candidates.map(Struct.get('entry')));
                            const hits = new Map(candidates.flatMap(({ file, entry }, index) => (entry.stamp === stamps[index] ? [[file, entry] as const] : [])));
                            const rootEdges = links.getOrInsertComputed(workspaceRoot, () => new Map());
                            rootEdges.clear();
                            hits.forEach((entry, file) => {
                                emitWarnings(entry.warnings);
                                rootEdges.set(file, entry.edges);
                            });
                            const hitResults: CreateNodesResultArray = hits
                                .entries()
                                .map(([file, { result }]) => [file, result] as const)
                                .toArray();
                            return yield* Array.match(
                                present.filter((file) => !hits.has(file)),
                                {
                                    onEmpty: () => Effect.succeed(hitResults),
                                    onNonEmpty: Effect.fnUntraced(function* (missed) {
                                        const stamp = hashArray(paths.WORKSPACE_MANIFESTS.map((at) => hashFile(join(workspaceRoot, at)) ?? ''));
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
                                        const pluginContext: PluginContext<Options> = {
                                            ...context,
                                            options,
                                            configFiles: present,
                                            pluginName,
                                            get exec() {
                                                return readExec(context);
                                            },
                                            executor: (name) => `${pluginName}:${name}`,
                                            nxExecutor: (name) => `${paths.library.name}:${name}`,
                                            targetName: (verb, tool) => resolveTargetName(options, verb, tool),
                                            isProject,
                                            isContained: paths.isContained,
                                            ancestors: paths.ancestors,
                                            input: (root) => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default'),
                                            relativize: (absolutePath) => paths.relativize(workspaceRoot, absolutePath),
                                            readJson,
                                            readDeclaredProjectName,
                                            readProjectName,
                                            resolveOutput: (template, root, projectName) => {
                                                const dir = paths.normalizeRoot(root);
                                                const interpolated = interpolate(normalizePath(template).replaceAll(/^\/+|\/+$/gu, ''), { workspaceRoot: '.', projectRoot: dir, projectName: projectName ?? readProjectName(dir) });
                                                return posix.normalize(normalizePath(interpolated)).replaceAll(/^\/+|\/+$/gu, '') || '.';
                                            },
                                            unregistered: (root, extraSources = []) => {
                                                const dir = paths.normalizeRoot(root);
                                                return { sources: Array.dedupe([escapeGlob(posix.join(dir, 'project.json')), escapeGlob(posix.join(dir, 'package.json')), ...paths.WORKSPACE_MANIFESTS, ...extraSources]) };
                                            },
                                            multiGlob: (globs, exclude) => multiGlobWithWorkspaceContext(workspaceRoot, [...globs], exclude === undefined ? undefined : [...exclude]),
                                            glob: (globs, exclude) => Effect.tryPromise({ try: () => multiGlobWithWorkspaceContext(workspaceRoot, [...globs], exclude === undefined ? undefined : [...exclude]), catch: (cause) => new Cause.UnknownError(cause, `workspace glob ${globs.join(' ')}`) }),
                                            platformInput: PLATFORM_INPUT,
                                        };
                                        const services = yield* Effect.context<never>();
                                        const evaluateFile = Effect.fnUntraced(
                                            function* (file: string, node: MaybeAsync<NodeResult | undefined>) {
                                                const stated: NodeResult = (yield* Effect.promise(() => resolveMaybeAsync(node))) ?? {};
                                                const shaped = Record.toEntries(stated.projects ?? {}).map(([root, { targets, clean, release, ...rest }]) => {
                                                    const rows = (Array.isArray<ProjectDefinition['targets']>(targets) ? targets : Record.toEntries(targets ?? {}).map(([name, target]): TargetRow => ({ name, target }))).map((row) => {
                                                        const base = row.merge === true ? spreadTarget(row.target) : row.target;
                                                        const metadata = {
                                                            ...(row.standalone === true && { standalone: true }),
                                                            ...(row.technology !== undefined && row.technology !== null && { technologies: [row.technology] }),
                                                            ...base.metadata,
                                                        };
                                                        return { name: row.name ?? resolveTargetName(options, row.verb, row.tool), target: { ...base, ...(Struct.keys(metadata).length > 0 && { metadata }) }, release: row.release === true, suppressed: row.technology === null };
                                                    });
                                                    const declared = Record.map(Record.fromEntries(rows.map(({ name, target }) => [name, target] as const)), (target): TargetConfiguration => {
                                                        const states = [target.options, ...Record.values<string, unknown>(target.configurations ?? {})].filter((held): held is { readonly outputs: readonly unknown[] } => Predicate.hasProperty(held, 'outputs') && Array.isArray(held.outputs));
                                                        return { ...(states.length > 0 && { outputs: Array.dedupe(states.flatMap(({ outputs }) => outputs.keys().toArray())).map((index) => `{options.outputs.${index}}`) }), ...target };
                                                    });
                                                    const releaseTargets = rows.filter(Struct.get('release')).map(Struct.get('name'));
                                                    const cleaned: CleanContribution = clean ?? {};
                                                    const cacheExtras = [cleaned.cacheCommands, cleaned.cacheFolders, cleaned.cachePatterns].some((list) => (list?.length ?? 0) > 0);
                                                    const cacheBase = Predicate.isObject(cleaned.configurations?.['cache']) ? cleaned.configurations['cache'] : undefined;
                                                    const cacheConfig = cacheExtras || cacheBase !== undefined ? { ...(cacheExtras && { cache: true }), ...cacheBase } : undefined;
                                                    const configurations = cleaned.configurations !== undefined || cacheConfig !== undefined ? { ...cleaned.configurations, ...(cacheConfig !== undefined && { cache: cacheConfig }) } : undefined;
                                                    const cleanOptions = Struct.pick(cleaned, ['commands', 'cwd', 'folders', 'patterns', 'cacheCommands', 'cacheFolders', 'cachePatterns']);
                                                    const combined = Record.union(
                                                        declared,
                                                        {
                                                            ...(releaseTargets.length > 0 && { [resolveTargetName(options, 'attach')]: { executor: `${paths.library.name}:attach`, dependsOn: withSpread(releaseTargets), inputs: ['...', { dependentTasksOutputFiles: '**/*' }], configurations: { release: {} } } }),
                                                            ...((Record.values(declared).some(({ outputs }) => outputs !== undefined && outputs.length > 0) || clean !== undefined) && {
                                                                [resolveTargetName(options, 'clean')]: spreadTarget({
                                                                    executor: `${paths.library.name}:clean`,
                                                                    ...(cleaned.dependsOn !== undefined && { dependsOn: cleaned.dependsOn }),
                                                                    ...(cleaned.parallelism !== undefined && { parallelism: cleaned.parallelism }),
                                                                    ...(Struct.keys(cleanOptions).length > 0 && { options: cleanOptions }),
                                                                    ...(configurations !== undefined && { configurations }),
                                                                    ...(cleaned.metadata !== undefined && { metadata: cleaned.metadata }),
                                                                }),
                                                            }),
                                                        },
                                                        (own, added) => mergeTargetConfigurations(own, added),
                                                    );
                                                    const resolvedRelease = release !== undefined && versionActions !== undefined && release.version?.versionActions === undefined ? { ...release, version: { versionActions, ...release.version } } : release;
                                                    return { root, rest, combined, suppressed: new Set(rows.filter(Struct.get('suppressed')).map(Struct.get('name'))), release: resolvedRelease, hasRelease: resolvedRelease !== undefined && Struct.keys(resolvedRelease).length > 0 };
                                                });
                                                const executors = shaped.flatMap(({ combined }) => Record.values(combined).flatMap(({ executor }) => Array.fromNullishOr(executor)));
                                                const modules = new Map<string | undefined, readonly string[]>(
                                                    Array.dedupe(executors).map((executor) => [
                                                        executor,
                                                        executor.startsWith('nx:')
                                                            ? Array.empty<string>()
                                                            : Option.fromUndefinedOr(executorClosures.get(`${workspaceRoot}\0${executor}`)).pipe(
                                                                  Option.filter((prior) => prior.files.length > 0 && hashArray(prior.files.map((at) => hashFile(at) ?? '')) === prior.stamp),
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
                                                                                  return { files: read, stamp: hashArray(read.map((at) => hashFile(at) ?? '')), modules: [join(folder, '**/*'), ...closure.filter((at) => !paths.isContained(relative(folder, at)))].map((at) => paths.relativize(workspaceRoot, at)) };
                                                                              },
                                                                          }),
                                                                      );
                                                                      executorClosures.set(`${workspaceRoot}\0${executor}`, computed);
                                                                      return computed;
                                                                  }),
                                                              ).modules,
                                                    ]),
                                                );
                                                const projects = Record.fromEntries(
                                                    shaped.map(({ root, rest, combined, suppressed, release, hasRelease }) => {
                                                        const finalized = Record.map(combined, (row: TargetConfiguration, name): TargetConfiguration => {
                                                            const quoted = row.executor === 'nx:run-commands' ? Struct.evolve(row, { options: quoteCommands, configurations: (held = {}) => Record.map(held, quoteCommands) }) : row;
                                                            const moduleInputs = (modules.get(quoted.executor) ?? []).map((at) => posix.join('{workspaceRoot}', at));
                                                            const baseInputs = quoted.inputs === undefined || (quoted.executor ?? quoted.command) === undefined || quoted.inputs.some(Predicate.hasProperty('externalDependencies')) ? quoted.inputs : [...quoted.inputs, { externalDependencies: [] }];
                                                            const inputs = baseInputs !== undefined || moduleInputs.length > 0 ? [...(baseInputs ?? ['default', '^default']), ...moduleInputs] : undefined;
                                                            const configured = hasRelease && name === 'nx-release-publish' ? { ...quoted, configurations: { release: {}, ...quoted.configurations } } : quoted;
                                                            return {
                                                                ...configured,
                                                                ...(inputs !== undefined && { inputs }),
                                                                ...(spec.technology !== undefined && !suppressed.has(name) && configured.metadata?.technologies === undefined && { metadata: { technologies: [spec.technology], ...configured.metadata } }),
                                                            };
                                                        });
                                                        const aggregates = Record.fromEntries(
                                                            Record.collect(
                                                                Array.groupBy(
                                                                    Record.toEntries(finalized).filter(([name]) => name.includes('--')),
                                                                    ([name]) => name.slice(0, name.indexOf('--')),
                                                                ),
                                                                (verb, members) => {
                                                                    const selective = SELECTIVE_VERBS.has(verb);
                                                                    return Array.match(selective ? members.filter(([, { metadata }]) => metadata?.['standalone'] !== true) : members, {
                                                                        onEmpty: () => [],
                                                                        onNonEmpty: (items) => [
                                                                            [
                                                                                resolveTargetName(options, verb),
                                                                                {
                                                                                    executor: 'nx:noop',
                                                                                    dependsOn: selective ? ['...', ...items.map(([target]) => ({ target, params: 'forward' as const }))] : [{ target: `${verb}--*`, params: 'forward' }],
                                                                                    inputs: Array.dedupe(['...', ...items.flatMap(([, { inputs = ['default', '^default'] }]) => inputs).map((entry) => (Predicate.hasProperty(entry, 'dependentTasksOutputFiles') ? { ...entry, transitive: true } : entry))]),
                                                                                } satisfies TargetConfiguration,
                                                                            ] as const,
                                                                        ],
                                                                    });
                                                                },
                                                            ).flat(),
                                                        );
                                                        const targets = Record.union(aggregates, finalized, (aggregate, own) => mergeTargetConfigurations(own, aggregate));
                                                        return [
                                                            root,
                                                            {
                                                                ...rest,
                                                                ...(hasRelease && { tags: Array.dedupe([...(rest.tags ?? []), 'release']) }),
                                                                ...(spec.technology !== undefined && rest.metadata?.technologies === undefined && { metadata: { technologies: [spec.technology], ...rest.metadata } }),
                                                                ...(hasRelease && { release }),
                                                                ...(Struct.keys(targets).length > 0 && { targets }),
                                                            } satisfies Omit<ProjectConfiguration, 'root'>,
                                                        ] as const;
                                                    }),
                                                );
                                                const result: CreateNodesResult = {
                                                    ...(Struct.keys(projects).length > 0 && { projects }),
                                                    ...(stated.externalNodes !== undefined && Struct.keys(stated.externalNodes).length > 0 && { externalNodes: { ...stated.externalNodes } }),
                                                };
                                                const warnings = stated.warnings ?? [];
                                                const edges = stated.edges ?? [];
                                                emitWarnings(warnings);
                                                rootEdges.set(file, edges);
                                                fresh.push(
                                                    ...(current && Array.isReadonlyArrayNonEmpty(stated.sources ?? [])
                                                        ? [
                                                              {
                                                                  file,
                                                                  result,
                                                                  sources: Array.dedupe([...(stated.sources ?? []), ...executors.flatMap((executor) => modules.get(executor) ?? [])]),
                                                                  listings: Array.dedupe(stated.listings ?? []),
                                                                  installed: stated.installed ?? [],
                                                                  environment: stated.environment ?? [],
                                                                  warnings,
                                                                  edges,
                                                              },
                                                          ]
                                                        : []),
                                                );
                                                return result;
                                            },
                                            (effect) => Effect.runPromiseWith(services)(effect),
                                        );
                                        const outcome = yield* Effect.exit(
                                            Effect.promise(() =>
                                                spec.prepare === undefined
                                                    ? createNodesFromFiles((file) => evaluateFile(file, spec.nodes(file, pluginContext)), missed, options, context)
                                                    : resolveMaybeAsync(spec.prepare(missed, pluginContext)).then((prepared) => createNodesFromFiles((file) => evaluateFile(file, spec.nodes(file, pluginContext, prepared)), missed, options, context)),
                                            ),
                                        );
                                        const freshStamps = yield* computeStamps(workspaceRoot, fresh);
                                        fresh.forEach(({ file, ...item }, index) => {
                                            const key = keyFor(file);
                                            cache.set(key, [{ code: digest.code, stamp: freshStamps[index] ?? '', ...item }, ...(cache.get(key) ?? []).filter((row) => row.code !== digest.code).slice(0, 1)]);
                                        });
                                        return [...hitResults, ...(yield* Effect.catchDefect(outcome, (defect) => Effect.die(defect instanceof AggregateCreateNodesError ? new AggregateCreateNodesError(defect.errors, [...hitResults, ...defect.partialResults]) : defect)))];
                                    }),
                                },
                            ).pipe(
                                Effect.ensuring(
                                    Effect.when(
                                        Effect.sync(() => cache.writeToDisk()),
                                        Effect.sync(() => fresh.length > 0 && getDaemonClientEnvGeneration() === envGeneration),
                                    ),
                                ),
                            );
                        }),
                    });
                },
                (effect) => Effect.runPromise(effect),
            ),
        ] satisfies CreateNodes<Options>,
        ...(createDependencies !== undefined && { createDependencies }),
        ...(preTasksExecution !== undefined && { preTasksExecution }),
        ...(postTasksExecution !== undefined && { postTasksExecution }),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

type createPlugin<Options = Record<string, unknown>> = PluginContext<Options>;

function createPlugin<Options, Prepared = undefined>(spec: PluginSpec<Options, Prepared> & { readonly options: Schema.Decoder<Options> }): NxPlugin<Options>;
function createPlugin<Prepared = undefined>(spec: PluginSpec<Record<string, unknown>, Prepared> & { readonly options?: undefined }): NxPlugin<Record<string, unknown>>;
function createPlugin<Options, Prepared = undefined>(spec: (PluginSpec<Options, Prepared> & { readonly options: Schema.Decoder<Options> }) | (PluginSpec<Record<string, unknown>, Prepared> & { readonly options?: undefined })): NxPlugin<Options> | NxPlugin<Record<string, unknown>> {
    return spec.options === undefined ? buildPlugin(spec, (raw) => (Predicate.isObject(raw) ? raw : {})) : buildPlugin(spec, (raw) => Result.getOrThrow(Schema.decodeResult(spec.options)(raw ?? {})));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { createPlugin };
