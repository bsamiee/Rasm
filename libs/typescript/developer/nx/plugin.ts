import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import { basename, dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import {
    AggregateCreateNodesError,
    type CreateDependencies,
    type CreateDependenciesContext,
    type CreateNodes,
    type CreateNodesContext,
    type CreateNodesFunction,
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
import { Array, Clock, Effect, Option, Predicate, Record, Result, Schema, type Scope, String, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { findImports } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import { paths } from '#/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type MaybeAsync<A> = A | Promise<A> | Effect.Effect<A, Error | readonly Error[], NodeServices | Scope.Scope>;

type CleanCommand = Array.NonEmptyReadonlyArray<string> | { readonly command: Array.NonEmptyReadonlyArray<string>; readonly cwd?: string; readonly env?: Readonly<Record<string, string>> };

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
    readonly targets?: Readonly<Record<string, TargetConfiguration>> | readonly TargetRow[];
    readonly clean?: CleanContribution;
}

interface StampTrackers {
    readonly sources: readonly string[];
    readonly listings: readonly string[];
    readonly installed: readonly string[];
    readonly environment: readonly string[];
}

interface NodeResult extends Partial<StampTrackers> {
    readonly projects?: Readonly<Record<string, ProjectDefinition>>;
    readonly externalNodes?: Readonly<Record<string, ProjectGraphExternalNode>>;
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
    readonly readProjectName: (root: string) => string;
    readonly resolveOutput: (template: string, root: string, projectName?: string) => string;
    readonly unregistered: (root: string, extraSources?: readonly string[]) => NodeResult;
    readonly multiGlob: (globs: readonly string[], exclude?: readonly string[]) => Promise<readonly (readonly string[])[]>;
}

type PluginIdentity = { readonly name: string; readonly module?: string } | { readonly name?: string; readonly module: string };

type PluginBase<Options> = PluginIdentity & {
    readonly glob: string;
    readonly technology?: string;
    readonly versionActions?: string | true;
    readonly worker?: string;
    readonly dependencies?: boolean;
    readonly hooks?: {
        readonly preTasksExecution?: (options: Options, context: Parameters<PreTasksExecution>[1]) => MaybeAsync<void>;
        readonly postTasksExecution?: (options: Options, context: Parameters<PostTasksExecution>[1]) => MaybeAsync<void>;
    };
};

type PluginSpec<Options, Prepared = undefined> = PluginBase<Options> &
    (
        | {
              readonly prepare: (missed: Array.NonEmptyReadonlyArray<string>, options: Options, context: PluginContext<Options>) => MaybeAsync<Prepared>;
              readonly nodes: (file: string, options: Options, context: PluginContext<Options>, prepared: Prepared) => MaybeAsync<NodeResult | undefined>;
          }
        | {
              readonly prepare?: undefined;
              readonly nodes: (file: string, options: Options, context: PluginContext<Options>) => MaybeAsync<NodeResult | undefined>;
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
const SPREAD_OPTION_KEYS = new Set(['commands', 'folders', 'patterns', 'cacheCommands', 'cacheFolders', 'cachePatterns']);

// --- [MODELS] --------------------------------------------------------------------------

const ProjectName = Schema.Struct({ name: Schema.NonEmptyString });
const PackageNxName = Schema.Struct({ nx: ProjectName });

// --- [SERVICES] ------------------------------------------------------------------------

const loadTime = Effect.runSync(Clock.currentTimeMillis);
const codeDigests = new Map<string, { readonly files: readonly string[]; readonly code: string }>();
const workspaceMatchers = new Map<string, { readonly stamp: string; readonly match: (relativePath: string) => boolean }>();
const executorClosures = new Map<string, { readonly files: readonly string[]; readonly stamp: string; readonly modules: readonly string[] }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveMaybeAsync = <A>(value: MaybeAsync<A>): Promise<A> => (Effect.isEffect(value) ? import('#/runtime').then(({ runtime }) => runtime(value)) : Promise.resolve(value));

const isBareSpecifier = (specifier: string): boolean => !specifier.startsWith('.') && !specifier.startsWith('#') && !specifier.startsWith('/') && !specifier.startsWith('file:');

const resolveSpecifier = (specifier: string, file: string, follow: (at: string) => boolean): Result.Result<string, string | undefined> => {
    if (isBuiltin(specifier)) {
        return Result.fail(undefined);
    }
    if (isBareSpecifier(specifier)) {
        const manifest = paths.findManifest(specifier, file);
        const real = manifest === undefined ? undefined : (UndefinedOr.liftThrowable((at: string) => realpathSync(at))(manifest) ?? manifest);
        if (manifest === undefined || (!follow(manifest) && (real === undefined || !follow(real)))) {
            return Result.fail(undefined);
        }
    }
    return Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => paths.findManifest(specifier, file) });
};

const resolveImports = (files: readonly string[], follow: (at: string) => boolean, seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const imports = findImports({ [paths.library.name]: [...files] }).flatMap(({ file, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const));
    const resolutions = imports.map(([specifier, file]) => resolveSpecifier(specifier, file, follow));
    const [modules, unresolved] = Array.partition(resolutions, (entry) => entry);
    const next = Array.dedupe(modules).filter((at) => isAbsolute(at) && follow(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathSync(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? resolveImports(next, follow, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(follow).map((folder) => join(folder, '**/*')), ...rest];
};

const readCodeDigest = (name: string, moduleUrl: string | undefined, workerUrl: string | undefined) => {
    const cached = codeDigests.getOrInsertComputed(moduleUrl ?? name, () => {
        if (moduleUrl === undefined) {
            return { files: [], code: hashArray([name, paths.library.version ?? '']) };
        }
        const entry = fileURLToPath(moduleUrl);
        const ownerManifest = paths.findManifest(moduleUrl);
        const ownerDir = ownerManifest === undefined ? undefined : dirname(ownerManifest);
        const siblingWorker = workerUrl === undefined ? Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(moduleUrl).resolve)('#/worker')) : [fileURLToPath(workerUrl)];
        const followCode = (at: string) => {
            const real = UndefinedOr.liftThrowable((file: string) => realpathSync(file))(at) ?? at;
            return !real.split(sep).includes('node_modules') || (ownerDir !== undefined && paths.isContained(relative(ownerDir, at)));
        };
        const files = Array.dedupe(resolveImports([entry, ...siblingWorker, import.meta.filename], followCode)).filter((at) => !at.endsWith('/**/*'));
        const code = hashArray([name, paths.library.version ?? '', ownerManifest === undefined ? '' : (hashFile(ownerManifest) ?? ''), ...files.map((file) => hashFile(file) ?? '')]);
        return { files, code };
    });
    const current = cached.files.every((file) => UndefinedOr.map(UndefinedOr.liftThrowable((at: string) => statSync(at))(file), ({ mtimeMs }) => Math.floor(mtimeMs) <= loadTime) ?? false);
    return { code: cached.code, current };
};

const readEnvironmentStamp = (names: readonly string[]): readonly (readonly [string, string | null])[] =>
    names.flatMap((spec): readonly (readonly [string, string | null])[] =>
        spec.endsWith('*') ? Array.filterMap(Record.toEntries(env), ([key, value]) => (key.startsWith(spec.slice(0, -1)) && Predicate.isString(value) ? Result.succeed([key, value] as const) : Result.failVoid)).toSorted(([left], [right]) => left.localeCompare(right)) : [[spec, env[spec] ?? null] as const],
    );

const computeStamps = (workspaceRoot: string, entries: readonly StampTrackers[]): Promise<readonly string[]> => {
    if (entries.length === 0) {
        return Promise.resolve([]);
    }
    const globs = entries.map(({ sources }) => [...sources]);
    const listingGroups = entries.map(({ listings }) => [...listings]);
    const listingsPromise = listingGroups.some((group) => group.length > 0) ? multiGlobWithWorkspaceContext(workspaceRoot, listingGroups.flat()) : Promise.resolve<string[][]>([]);
    return Promise.all([hashMultiGlobWithWorkspaceContext(workspaceRoot, globs), listingsPromise]).then(([sourceHashes, allListed]) => {
        const offsets = Array.scan(listingGroups, 0, (total, group) => total + group.length);
        return entries.map(({ installed, environment }, index) => {
            const start = offsets[index] ?? 0;
            const end = offsets[index + 1] ?? start;
            const listed = allListed.slice(start, end).flat().toSorted();
            return hashArray([sourceHashes[index] ?? '', hashArray(listed), hashObject(installed.map((at) => [at, hashFile(at)])), hashObject(readEnvironmentStamp(environment))]);
        });
    });
};

const getWorkspaceMatcher = (workspaceRoot: string) => {
    const stamp = hashArray(paths.WORKSPACE_MANIFESTS.map((at) => hashFile(join(workspaceRoot, at)) ?? ''));
    const cached = workspaceMatchers.get(workspaceRoot);
    if (cached?.stamp === stamp) {
        return cached.match;
    }
    const match = buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file))));
    workspaceMatchers.set(workspaceRoot, { stamp, match });
    return match;
};

const isProjectRoot = (workspaceRoot: string) => (root: string) => {
    const dir = paths.normalizeRoot(root);
    return existsSync(join(workspaceRoot, dir, 'project.json')) || (getWorkspaceMatcher(workspaceRoot)(posix.join(dir, 'package.json')) && existsSync(join(workspaceRoot, dir, 'package.json')));
};

const findExecutorModules = (workspaceRoot: string, isProject: (root: string) => boolean) => {
    const inWorkspace = (at: string) => paths.isWorkspacePath(relative(workspaceRoot, at));
    return (executor: string): readonly string[] => {
        if (executor.startsWith('nx:')) {
            return [];
        }
        const cacheKey = `${workspaceRoot}\0${executor}`;
        const prior = executorClosures.get(cacheKey);
        if (prior !== undefined && prior.files.length > 0 && hashArray(prior.files.map((file) => hashFile(file) ?? '')) === prior.stamp) {
            return prior.modules;
        }
        const [provider, name] = parseExecutor(executor);
        const folder = Option.liftThrowable(readModulePackageJson)(provider, [workspaceRoot]).pipe(
            Option.filter(({ path }) => Predicate.and(paths.isWorkspacePath, isProject)(paths.relativize(workspaceRoot, dirname(path)))),
            Option.flatMapNullishOr(({ path, packageJson }) => UndefinedOr.map(packageJson.executors, (at) => join(dirname(path), at))),
            Option.flatMap((at) => Option.filterMap(Option.fromUndefinedOr(readJsonFile<ExecutorsJson>(at).executors?.[name]), (entry) => (Predicate.isString(entry) ? Result.failVoid : Result.succeed(dirname(join(dirname(at), entry.schema)))))),
        );
        const computed = Option.match(folder, {
            onNone: () => ({ files: [] as readonly string[], stamp: '', modules: [] as readonly string[] }),
            onSome: (root) => {
                const raw = resolveImports(
                    readdirSync(root, { recursive: true, withFileTypes: true })
                        .filter((entry) => entry.isFile())
                        .map((entry) => join(entry.parentPath, entry.name)),
                    inWorkspace,
                );
                const files = raw.filter((at) => !at.endsWith('/**/*'));
                const modules = [join(root, '**/*'), ...raw.filter((at) => !paths.isContained(relative(root, at)))].map((at) => paths.relativize(workspaceRoot, at));
                return { files, stamp: hashArray(files.map((file) => hashFile(file) ?? '')), modules };
            },
        });
        executorClosures.set(cacheKey, computed);
        return computed.modules;
    };
};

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

const scopeCommandEntry = (entry: unknown, cwd: string | undefined, entryEnv: Readonly<Record<string, unknown>> | undefined): unknown => {
    if (entry === '...' || (cwd === undefined && entryEnv === undefined)) {
        return entry;
    }
    if (Predicate.hasProperty(entry, 'command')) {
        const ownCwd = Predicate.hasProperty(entry, 'cwd') && Predicate.isString(entry.cwd) ? entry.cwd : cwd;
        const ownEnv = Predicate.hasProperty(entry, 'env') && Predicate.isObject(entry.env) ? { ...entryEnv, ...entry.env } : entryEnv;
        return { ...entry, ...(ownCwd !== undefined && { cwd: ownCwd }), ...(ownEnv !== undefined && { env: ownEnv }) };
    }
    return { command: entry, ...(cwd !== undefined && { cwd }), ...(entryEnv !== undefined && { env: entryEnv }) };
};

const applySpreadToTarget = (target: TargetConfiguration): TargetConfiguration => {
    const rawOptions: unknown = target.options;
    const scopeRun = target.executor === `${paths.library.name}:run` && Predicate.isObject(rawOptions) && Array.isArray(rawOptions['commands']);
    const sharedCwd = scopeRun && Predicate.isString(rawOptions['cwd']) ? rawOptions['cwd'] : undefined;
    const sharedEnv = scopeRun && Predicate.isObject(rawOptions['env']) ? rawOptions['env'] : undefined;
    const options = Predicate.isObject(rawOptions)
        ? Record.filterMap(rawOptions, (value, key) => {
              if (scopeRun && ((key === 'cwd' && sharedCwd !== undefined) || (key === 'env' && sharedEnv !== undefined))) {
                  return Result.failVoid;
              }
              if (SPREAD_OPTION_KEYS.has(key) && Array.isArray(value)) {
                  return Result.succeed(withSpread(scopeRun && key === 'commands' ? value.map((item) => scopeCommandEntry(item, sharedCwd, sharedEnv)) : value));
              }
              return Result.succeed(value);
          })
        : rawOptions;
    return {
        ...target,
        ...(target.dependsOn !== undefined && { dependsOn: withSpread(target.dependsOn) }),
        ...(target.inputs !== undefined && { inputs: withSpread(target.inputs) }),
        ...(target.outputs !== undefined && { outputs: withSpread(target.outputs) }),
        ...(options !== undefined && { options }),
    };
};

const buildCleanTarget = (contribution: CleanContribution | undefined): TargetConfiguration => {
    if (contribution === undefined) {
        return { executor: `${paths.library.name}:clean` };
    }
    const scope = (entry: CleanCommand): CleanCommand => {
        if (contribution.cwd === undefined) {
            return entry;
        }
        return Predicate.hasProperty(entry, 'command') ? { ...entry, cwd: entry.cwd ?? contribution.cwd } : { command: entry, cwd: contribution.cwd };
    };
    const options = {
        ...(contribution.commands !== undefined && { commands: withSpread(contribution.commands.map(scope)) }),
        ...(contribution.folders !== undefined && { folders: withSpread(contribution.folders) }),
        ...(contribution.patterns !== undefined && { patterns: withSpread(contribution.patterns) }),
        ...(contribution.cacheCommands !== undefined && { cacheCommands: withSpread(contribution.cacheCommands.map(scope)) }),
        ...(contribution.cacheFolders !== undefined && { cacheFolders: withSpread(contribution.cacheFolders) }),
        ...(contribution.cachePatterns !== undefined && { cachePatterns: withSpread(contribution.cachePatterns) }),
    };
    const hasCacheExtras = [contribution.cacheCommands, contribution.cacheFolders, contribution.cachePatterns].some((list) => (list?.length ?? 0) > 0);
    const cacheBase = Predicate.isObject(contribution.configurations?.['cache']) ? contribution.configurations['cache'] : undefined;
    const cacheConfig = hasCacheExtras || cacheBase !== undefined ? { ...(hasCacheExtras && { cache: true }), ...cacheBase } : undefined;
    const configurations = contribution.configurations !== undefined || cacheConfig !== undefined ? { ...contribution.configurations, ...(cacheConfig !== undefined && { cache: cacheConfig }) } : undefined;
    return {
        executor: `${paths.library.name}:clean`,
        ...(contribution.dependsOn !== undefined && { dependsOn: withSpread(contribution.dependsOn) }),
        ...(contribution.parallelism !== undefined && { parallelism: contribution.parallelism }),
        ...(Struct.keys(options).length > 0 && { options }),
        ...(configurations !== undefined && { configurations }),
        ...(contribution.metadata !== undefined && { metadata: contribution.metadata }),
    };
};

const isTargetRows = (targets: ProjectDefinition['targets']): targets is readonly TargetRow[] => Array.isArray(targets);

const normalizeDeclaredTargets = (rawTargets: ProjectDefinition['targets'], options: unknown) => {
    if (rawTargets === undefined || !isTargetRows(rawTargets)) {
        return { declared: rawTargets ?? {}, releaseTargets: Array.empty<string>(), suppressedTech: new Set<string>() };
    }
    const rows = rawTargets.map((row) => {
        const name = row.name ?? resolveTargetName(options, row.verb, row.tool);
        const base = row.merge === true ? applySpreadToTarget(row.target) : row.target;
        const metadata = {
            ...(row.standalone === true && { standalone: true }),
            ...(row.technology !== undefined && row.technology !== null && { technologies: [row.technology] }),
            ...base.metadata,
        };
        return { name, target: { ...base, ...(Struct.keys(metadata).length > 0 && { metadata }) }, release: row.release === true, suppressed: row.technology === null };
    });
    return {
        declared: Record.fromEntries(rows.map(({ name, target }) => [name, target] as const)),
        releaseTargets: rows.filter(Struct.get('release')).map(Struct.get('name')),
        suppressedTech: new Set(rows.filter(Struct.get('suppressed')).map(Struct.get('name'))),
    };
};

const buildAggregates = (targets: Readonly<Record<string, TargetConfiguration>>, options: unknown): Record<string, TargetConfiguration> => {
    const groups = Array.groupBy(
        Record.toEntries(targets).filter(([name]) => name.includes('--')),
        ([name]) => name.slice(0, name.indexOf('--')),
    );
    return Record.fromEntries(
        Record.collect(groups, (verb, members) => {
            const selective = SELECTIVE_VERBS.has(verb);
            const included = selective ? members.filter(([, { metadata }]) => metadata?.['standalone'] !== true) : members;
            if (!Array.isReadonlyArrayNonEmpty(included)) {
                return [];
            }
            const aggregate: TargetConfiguration = {
                executor: 'nx:noop',
                dependsOn: selective ? ['...', ...included.map(([target]) => ({ target, params: 'forward' as const }))] : [{ target: `${verb}--*`, params: 'forward' }],
                inputs: Array.dedupe(['...', ...included.flatMap(([, { inputs = ['default', '^default'] }]) => inputs).map((entry) => (Predicate.hasProperty(entry, 'dependentTasksOutputFiles') ? { ...entry, transitive: true } : entry))]),
            };
            return [[resolveTargetName(options, verb), aggregate] as const];
        }).flat(),
    );
};

const finalizeTarget = (row: TargetConfiguration, name: string, hasRelease: boolean, technology: string | undefined, suppressed: boolean, findModules: (executor: string) => readonly string[]) => {
    const quoted = row.executor === 'nx:run-commands' ? Struct.evolve(row, { options: quoteCommands, configurations: (stated = {}) => Record.map(stated, quoteCommands) }) : row;
    const modules = UndefinedOr.match(quoted.executor, { onUndefined: Array.empty<string>, onDefined: findModules });
    const moduleInputs = modules.map((at) => posix.join('{workspaceRoot}', at));
    const baseInputs = quoted.inputs === undefined || (quoted.executor ?? quoted.command) === undefined || quoted.inputs.some(Predicate.hasProperty('externalDependencies')) ? quoted.inputs : [...quoted.inputs, { externalDependencies: [] }];
    const inputs = baseInputs !== undefined || moduleInputs.length > 0 ? [...(baseInputs ?? ['default', '^default']), ...moduleInputs] : undefined;
    const withReleaseConfig = hasRelease && name === 'nx-release-publish' ? { ...quoted, configurations: { release: {}, ...quoted.configurations } } : quoted;
    const metadata = technology !== undefined && !suppressed && withReleaseConfig.metadata?.technologies === undefined ? { technologies: [technology], ...withReleaseConfig.metadata } : withReleaseConfig.metadata;
    return { target: { ...withReleaseConfig, ...(inputs !== undefined && { inputs }), ...(metadata !== undefined && { metadata }) } satisfies TargetConfiguration, modules };
};

const completeProject = (definition: ProjectDefinition, options: unknown, technology: string | undefined, versionActions: string | undefined, findModules: (executor: string) => readonly string[]) => {
    const { targets: rawTargets, clean, release, ...rest } = definition;
    const { declared, releaseTargets, suppressedTech } = normalizeDeclaredTargets(rawTargets, options);
    const withOutputs = Record.map(declared, (target): TargetConfiguration => {
        const states = [target.options, ...Record.values<string, unknown>(target.configurations ?? {})].filter((held): held is { readonly outputs: readonly unknown[] } => Predicate.hasProperty(held, 'outputs') && Array.isArray(held.outputs));
        const listed = states.flatMap(({ outputs }) => outputs.map((_, index) => `{options.outputs.${index}}`));
        return { ...(states.length > 0 && { outputs: Array.dedupe(listed) }), ...target };
    });
    const hasOutputs = Record.values(withOutputs).some(({ outputs }) => outputs !== undefined && outputs.length > 0);
    const extraTargets: Record<string, TargetConfiguration> = {
        ...(releaseTargets.length > 0 && { [resolveTargetName(options, 'attach')]: { executor: `${paths.library.name}:attach`, dependsOn: withSpread(releaseTargets), inputs: ['...', { dependentTasksOutputFiles: '**/*' }], configurations: { release: {} } } }),
        ...((hasOutputs || clean !== undefined) && { [resolveTargetName(options, 'clean')]: buildCleanTarget(clean) }),
    };
    const combined = Record.union(withOutputs, extraTargets, (own, added) => mergeTargetConfigurations(own, added));
    const resolvedRelease = release !== undefined && versionActions !== undefined && release.version?.versionActions === undefined ? { ...release, version: { versionActions, ...release.version } } : release;
    const hasRelease = resolvedRelease !== undefined && Struct.keys(resolvedRelease).length > 0;
    const finalizedPairs = Record.toEntries(combined).map(([name, row]) => [name, finalizeTarget(row, name, hasRelease, technology, suppressedTech.has(name), findModules)] as const);
    const finalized = Record.fromEntries(finalizedPairs.map(([name, { target }]) => [name, target] as const));
    const targets = Record.union(buildAggregates(finalized, options), finalized, (aggregate, own) => mergeTargetConfigurations(own, aggregate));
    const tags = hasRelease ? Array.dedupe([...(rest.tags ?? []), 'release']) : rest.tags;
    const projectMetadata = technology !== undefined && rest.metadata?.technologies === undefined ? { technologies: [technology], ...rest.metadata } : rest.metadata;
    return {
        project: {
            ...rest,
            ...(tags !== undefined && { tags }),
            ...(projectMetadata !== undefined && { metadata: projectMetadata }),
            ...(hasRelease && { release: resolvedRelease }),
            ...(Struct.keys(targets).length > 0 && { targets }),
        } satisfies Omit<ProjectConfiguration, 'root'>,
        executorSources: Array.dedupe(finalizedPairs.flatMap(([, { modules }]) => modules)),
    };
};

const emitWarnings = (warnings: readonly string[]) => {
    warnings.forEach((warning) => emitPluginWorkerLog('warn', warning));
};

const extractPackageName = (raw: unknown) =>
    Schema.decodeUnknownOption(PackageNxName)(raw).pipe(
        Option.map(({ nx }) => nx.name),
        Option.orElse(() => Schema.decodeUnknownOption(ProjectName)(raw).pipe(Option.map(Struct.get('name')))),
    );

const makePluginContext = <Options>(context: CreateNodesContext, pluginName: string, options: Options, files: readonly string[], isProject: (root: string) => boolean): PluginContext<Options> => {
    const { workspaceRoot } = context;
    const projectNames = new Map<string, string>();
    let cachedExec: string | null = null;
    const readRawJson = (file: string) => Option.liftThrowable(readJsonFile)(isAbsolute(file) ? file : join(workspaceRoot, file));
    const readJson = <A>(file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => readRawJson(file).pipe(Option.flatMap(Schema.decodeUnknownOption(schema)));
    const readProjectName = (root: string): string => {
        const dir = paths.normalizeRoot(root);
        return projectNames.getOrInsertComputed(dir, () =>
            readJson(posix.join(dir, 'project.json'), ProjectName).pipe(
                Option.map(Struct.get('name')),
                Option.orElse(() => readRawJson(posix.join(dir, 'package.json')).pipe(Option.flatMap(extractPackageName))),
                Option.getOrElse(() => (dir === '.' ? basename(workspaceRoot) : posix.basename(dir))),
            ),
        );
    };
    return {
        ...context,
        options,
        configFiles: files,
        pluginName,
        get exec() {
            cachedExec ??= getPackageManagerCommand(detectPackageManager(workspaceRoot), workspaceRoot).exec;
            return cachedExec;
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
        readProjectName,
        resolveOutput: (template, root, projectName) => {
            const dir = paths.normalizeRoot(root);
            const cleaned = normalizePath(template).replaceAll(/^\/+|\/+$/gu, '');
            const interpolated = interpolate(cleaned, { workspaceRoot: '.', projectRoot: dir, projectName: projectName ?? readProjectName(dir) });
            return posix.normalize(normalizePath(interpolated)).replaceAll(/^\/+|\/+$/gu, '') || '.';
        },
        unregistered: (root, extraSources = []) => {
            const dir = paths.normalizeRoot(root);
            return { sources: Array.dedupe([escapeGlob(posix.join(dir, 'project.json')), escapeGlob(posix.join(dir, 'package.json')), ...paths.WORKSPACE_MANIFESTS, ...extraSources]) };
        },
        multiGlob: (globs, exclude) => multiGlobWithWorkspaceContext(workspaceRoot, [...globs], exclude === undefined ? undefined : [...exclude]),
    };
};

const buildPlugin = <Options, Prepared>(spec: PluginSpec<Options, Prepared>, decodeOptions: (raw: Options | undefined) => Options): NxPlugin<Options> => {
    const pluginName = spec.name ?? (spec.module === undefined ? '' : paths.readPackageName(spec.module));
    const versionActions = spec.versionActions === true ? `${pluginName}/version-actions` : spec.versionActions;
    const links = new Map<string, Map<string, readonly RawProjectGraphDependency[]>>();

    const nodes: CreateNodesFunction<Options> = (files, raw, context) => {
        const { workspaceRoot } = context;
        const options = decodeOptions(raw);
        if (files.length === 0) {
            links.get(workspaceRoot)?.clear();
            return [];
        }
        const { code, current } = readCodeDigest(pluginName, spec.module, spec.worker);
        const cache = new PluginCache<readonly CacheEntry[]>(join(workspaceDataDirectoryForWorkspace(workspaceRoot), `${pluginName.replace(/^@/u, '').replaceAll('/', '-')}.hash`));
        const envGeneration = getDaemonClientEnvGeneration();
        const keyFor = (file: string) => hashObject({ file, options, workspaceRoot });
        let dirty = false;

        const candidates = current
            ? files.flatMap((file) => {
                  const entry = (cache.get(keyFor(file)) ?? []).find((row) => row.code === code);
                  return entry === undefined ? [] : [{ file, entry }];
              })
            : [];

        const runMissed = (missed: Array.NonEmptyReadonlyArray<string>, hitResults: CreateNodesResultArray, rootEdges: Map<string, readonly RawProjectGraphDependency[]>): Promise<CreateNodesResultArray> => {
            const isProject = isProjectRoot(workspaceRoot);
            const findModules = findExecutorModules(workspaceRoot, isProject);
            const pluginContext = makePluginContext(context, pluginName, options, files, isProject);
            const freshCacheable: (Omit<CacheEntry, 'code' | 'stamp'> & { readonly file: string })[] = [];

            const evaluateFile = (file: string, rawNode: MaybeAsync<NodeResult | undefined>): Promise<CreateNodesResult> =>
                resolveMaybeAsync(rawNode).then((rawResult): CreateNodesResult => {
                    if (rawResult === undefined) {
                        return {};
                    }
                    const completed = Record.toEntries(rawResult.projects ?? {}).map(([root, def]) => ({ root, ...completeProject(def, options, spec.technology, versionActions, findModules) }));
                    const projects = Record.fromEntries(completed.map(({ root, project }) => [root, project] as const));
                    const result: CreateNodesResult = {
                        ...(Struct.keys(projects).length > 0 && { projects }),
                        ...(rawResult.externalNodes !== undefined && Struct.keys(rawResult.externalNodes).length > 0 && { externalNodes: { ...rawResult.externalNodes } }),
                    };
                    const warnings = rawResult.warnings ?? [];
                    const edges = rawResult.edges ?? [];
                    emitWarnings(warnings);
                    if (edges.length > 0) {
                        rootEdges.set(file, edges);
                    }
                    if (current && (rawResult.sources?.length ?? 0) > 0) {
                        freshCacheable.push({
                            file,
                            result,
                            sources: Array.dedupe([...(rawResult.sources ?? []), ...completed.flatMap(Struct.get('executorSources'))]),
                            listings: Array.dedupe(rawResult.listings ?? []),
                            installed: rawResult.installed ?? [],
                            environment: rawResult.environment ?? [],
                            warnings,
                            edges,
                        });
                    }
                    return result;
                });

            const persistFresh = () =>
                computeStamps(workspaceRoot, freshCacheable).then((stamps) => {
                    freshCacheable.forEach(({ file, ...item }, index) => {
                        const key = keyFor(file);
                        const prior = cache.get(key) ?? [];
                        cache.set(key, [{ code, stamp: stamps[index] ?? '', ...item }, ...prior.filter((row) => row.code !== code).slice(0, 1)]);
                        dirty = true;
                    });
                    return null;
                });

            const freshPromise =
                spec.prepare === undefined
                    ? createNodesFromFiles((file) => evaluateFile(file, spec.nodes(file, options, pluginContext)), missed, options, context)
                    : resolveMaybeAsync(spec.prepare(missed, options, pluginContext)).then((prepared) => createNodesFromFiles((file) => evaluateFile(file, spec.nodes(file, options, pluginContext, prepared)), missed, options, context));

            return freshPromise
                .then((freshResults) => persistFresh().then(() => [...hitResults, ...freshResults]))
                .catch((error: unknown) =>
                    persistFresh().then(() => {
                        if (error instanceof AggregateCreateNodesError) {
                            throw new AggregateCreateNodesError(error.errors, [...hitResults, ...error.partialResults]);
                        }
                        throw error;
                    }),
                );
        };

        return computeStamps(workspaceRoot, candidates.map(Struct.get('entry')))
            .then((stamps): Promise<CreateNodesResultArray> | CreateNodesResultArray => {
                const hits = new Map(candidates.flatMap(({ file, entry }, index) => (entry.stamp === stamps[index] ? [[file, entry] as const] : [])));
                const missed = files.filter((file) => !hits.has(file));
                const rootEdges = links.getOrInsertComputed(workspaceRoot, () => new Map());
                rootEdges.clear();
                hits.forEach((entry, file) => {
                    emitWarnings(entry.warnings);
                    if (entry.edges.length > 0) {
                        rootEdges.set(file, entry.edges);
                    }
                });
                const hitResults: CreateNodesResultArray = files.flatMap((file) => {
                    const hit = hits.get(file);
                    return hit === undefined ? [] : [[file, hit.result] as const];
                });
                return Array.isReadonlyArrayNonEmpty(missed) ? runMissed(missed, hitResults, rootEdges) : hitResults;
            })
            .finally(() => {
                if (dirty && getDaemonClientEnvGeneration() === envGeneration) {
                    cache.writeToDisk();
                }
            });
    };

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
        createNodes: [spec.glob, nodes] satisfies CreateNodes<Options>,
        ...(createDependencies !== undefined && { createDependencies }),
        ...(preTasksExecution !== undefined && { preTasksExecution }),
        ...(postTasksExecution !== undefined && { postTasksExecution }),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function createPlugin<Options, Prepared = undefined>(spec: PluginSpec<Options, Prepared> & { readonly options: Schema.Decoder<Options> }): NxPlugin<Options>;
function createPlugin<Prepared = undefined>(spec: PluginSpec<Record<string, unknown>, Prepared> & { readonly options?: undefined }): NxPlugin<Record<string, unknown>>;
function createPlugin<Options, Prepared = undefined>(spec: (PluginSpec<Options, Prepared> & { readonly options: Schema.Decoder<Options> }) | (PluginSpec<Record<string, unknown>, Prepared> & { readonly options?: undefined })): NxPlugin<Options> | NxPlugin<Record<string, unknown>> {
    if (spec.options !== undefined) {
        const schema = spec.options;
        return buildPlugin(spec, (raw) => Result.getOrThrow(Schema.decodeResult(schema)(raw ?? {})));
    }
    return buildPlugin(spec, (raw) => (Predicate.isObject(raw) ? raw : {}));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { createPlugin };
