import { AsyncLocalStorage } from 'node:async_hooks';
import { accessSync, constants, existsSync, lstatSync, readdirSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import operatingSystem from 'node:os';
import { basename, dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import process from 'node:process';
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
    type ExecutorsJson,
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
} from '@nx/devkit';
import {
    buildPackageJsonPatterns,
    buildPackageJsonWorkspacesMatcher,
    createProjectRootMappingsFromProjectConfigurations,
    emitPluginWorkerLog,
    getDaemonClientEnvGeneration,
    getNamedInputs,
    globWithWorkspaceContext,
    hashFile,
    hashObject,
    interpolate,
    isRelativePath,
    mergeTargetConfigurations,
    type PackageJson,
    parseExecutor,
    PluginCache,
    quoteShellArg,
} from '@nx/devkit/internal';
import type { walkTsconfigExtendsChain } from '@nx/js/internal';
import { Array, Cause, Effect, Equal, Filter, Formatter, Function, Match, Number, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { TargetConfiguration } from 'nx/src/config/workspace-json-project-json';
import { splitInputsIntoSelfAndDependencies } from 'nx/src/hasher/task-hasher';
import { findImports } from 'nx/src/native';
import { LOCKFILES } from 'nx/src/plugins/js/lock-file/lock-file-names';
import { getPackageNameFromImportPath } from 'nx/src/utils/get-package-name-from-import-path';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import { type Argument, type Expression, parseSync, Visitor } from 'oxc-parser';
import { CodegenModule } from '#/codegen-module';
import { evaluate } from '#/evaluate';
import type { cleanExecutor } from '#/executors/clean/executor';
import type { releasePublishExecutor } from '#/executors/release-publish/executor';
import type { upgradeExecutor } from '#/executors/upgrade/executor';
import type { Launch } from '#/launch';
import type { NxRuntime } from '#/runtime';
import { Traversal } from '#/traversal';
import { NxWorkspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'nx/src/config/workspace-json-project-json' {
    interface TargetConfiguration<T> {
        weight?: number;
    }

    interface TargetDependencyConfig {
        configuration?: string;
    }
}

type MaybeAsync<A> = A | Promise<A> | Effect.Effect<A, Error | readonly Error[], NxRuntime['Services']>;
type StampTrackers = { readonly folders: readonly string[]; readonly sources: readonly string[]; readonly listings: readonly string[]; readonly installed: readonly string[]; readonly environment: readonly (string | { readonly ignoreCase: string })[]; readonly executables: readonly string[] };
type TargetNames = Readonly<Partial<Record<`${string}TargetName`, string>>>;

type CleanContribution = Omit<(typeof cleanExecutor)['options']['Encoded'], 'cache' | 'dryRun'> & Pick<TargetConfiguration, 'dependsOn' | 'parallelism' | 'metadata'> & { readonly cwd?: string };

type TargetRow = ({ readonly name: string; readonly verb?: never } | { readonly name?: never; readonly verb: string }) & {
    readonly target: TargetConfiguration;
    readonly release?: boolean;
    readonly systems?: readonly string[];
    readonly platforms?: readonly (typeof NxWorkspace.Platform.Type)[];
    readonly configurations?: Record.ReadonlyRecord<string, readonly (typeof NxWorkspace.Platform.Type)[]>;
    readonly local?: typeof NxWorkspace.Local.Type;
    readonly technology?: string | null;
    readonly variant?: string;
    readonly merge?: boolean;
    readonly channels?: readonly (typeof Launch.Channel.Type)[];
    readonly randomSeed?: typeof Launch.RandomSeed.Type;
    readonly toolchain?: typeof Launch.Toolchain.Type;
};

type TargetDescription = Pick<TargetRow, 'technology'> & { readonly description?: string; readonly help?: string };

type ProjectDefinition = Omit<ProjectConfiguration, 'root' | 'targets' | 'metadata'> & {
    readonly metadata?: ProjectConfiguration['metadata'] & Pick<TargetRow, 'channels' | 'platforms'>;
    readonly targets?: Record.ReadonlyRecord<string, TargetConfiguration> | readonly TargetRow[];
    readonly clean?: CleanContribution | readonly CleanContribution[];
};

type NodeResult = Partial<StampTrackers> & { readonly projects?: Record.ReadonlyRecord<string, ProjectDefinition>; readonly externalNodes?: Record.ReadonlyRecord<string, ProjectGraphExternalNode>; readonly edges?: readonly RawProjectGraphDependency[]; readonly warnings?: readonly string[] };
type PluginContext<Options> = ReturnType<typeof makePluginContext<Options>>;
type Plugin<Options = unknown> = { readonly Context: PluginContext<Options>; readonly CleanContribution: CleanContribution; readonly ProjectDefinition: ProjectDefinition; readonly TargetRow: TargetRow; readonly NodeResult: NodeResult };

type AnswerEntry = { readonly key: string; readonly answers: Record.ReadonlyRecord<string, { readonly stamp: string; readonly answer: unknown }> };
type InstalledFile = { readonly identity: string; readonly hash: string };
type WorkspacePatterns = { readonly definitions: string; readonly patterns: ReturnType<typeof buildPackageJsonPatterns> };
type CacheEntry = StampTrackers & { readonly file: string; readonly result: CreateNodesResult; readonly warnings: readonly string[]; readonly edges: readonly RawProjectGraphDependency[] };

type StoredNodes = {
    readonly workspaceRoot?: string;
    readonly code: string;
    readonly cores?: number;
    readonly parallel?: number;
    readonly workspaces: WorkspacePatterns;
    readonly groups: readonly { readonly environment: CacheEntry['environment']; readonly nodes: readonly (Omit<CacheEntry, 'environment'> & { readonly stamp: string })[] }[];
};

type Answers<A, I> = {
    readonly name: string;
    readonly key: string;
    readonly schema: Schema.Codec<A, I>;
    readonly files: readonly string[];
    readonly tracks: (answer: A, file: string) => Partial<Omit<StampTrackers, 'folders'>>;
    readonly answer: (stale: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<Record.ReadonlyRecord<string, Result.Result<A, Error>>, Error | readonly Error[], NxRuntime['Services']>;
};

type PackageClosure = { readonly workspace: readonly { readonly name: string; readonly root: string }[]; readonly packages: readonly string[]; readonly installed: readonly string[] };
type ImportResult = PackageClosure & { readonly files: readonly string[]; readonly folders: readonly string[]; readonly manifests: readonly string[]; readonly edges: readonly (readonly [from: string, to: string])[]; readonly dynamic: readonly (PackageClosure & { readonly name: string })[] };

const DigestEntry = Schema.Struct({ files: Schema.Array(Schema.String), hashes: Schema.String.pipe(Schema.NullOr, Schema.Array) });
const Limits = Schema.Struct({ os: NxWorkspace.listOf(Schema.String), ...NxWorkspace.dependencyFields });
const PackageSettings = Schema.Struct({ nx: Schema.Unknown });
const ProjectName = Schema.Struct({ name: Schema.NonEmptyString });
const ProjectSettings = Schema.Struct({ metadata: Schema.Struct({ host: Schema.optionalKey(Schema.NonEmptyString), platforms: NxWorkspace.listOf(NxWorkspace.Platform) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), implicitDependencies: NxWorkspace.listOf(Schema.String) });
const ProjectTargets = Schema.Struct({ targets: Schema.Record(Schema.String, Schema.Unknown) });
const Surroundings = Schema.Struct({ cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) });
const Words = Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^(?!.*\{args)/sv)));

class ConfigCache extends Map<string, unknown> {
    readonly unreadable = new Set<string>();

    override set(path: string, raw: unknown): this {
        return raw === null ? this.miss(path) : super.set(path, raw);
    }

    private miss(path: string): this {
        this.unreadable.add(path);
        return this;
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const activeGraph = new AsyncLocalStorage<ReturnType<typeof createGraphMemory>>();
const graphs = new WeakMap<CreateNodesContext['nxJsonConfiguration'], Map<string, ReturnType<typeof createGraphMemory>>>();

const CONFIG_EXTENSIONS = ['js', 'mjs', 'ts', 'cjs', 'mts', 'cts'];
const EMPTY_MANIFEST = Schema.decodeSync(Limits)({});
const LAUNCH = `${NxWorkspace.ownManifest.name}/launch`;
const NX_RUN = 'nx:run-commands';
const PROJECT_MANIFESTS = ['project.json', 'package.json'] as const;
const RELEASE_PUBLISH = 'nx-release-publish';
const ROOT_CONFIGS = ['tsconfig.base.json', 'tsconfig.json'];
const RUN = `${NxWorkspace.ownManifest.name}:run`;
const SCRIPT = /\.[cm]?[jt]sx?$/v;
const SEQUENCED_EXECUTORS = new Set(['clean', 'upgrade'].map((n) => `${NxWorkspace.ownManifest.name}:${n}`));
const SPREAD_OPTION_KEYS = new Set(['commands', 'patterns', 'cacheCommands', 'cachePatterns']);
const SUITES = new Set(['test', 'test-host']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDigestCache = Schema.decodeUnknownOption(DigestEntry);
const decodeNames = Schema.decodeUnknownSync(Schema.Record(Schema.String, Schema.NonEmptyString));
const decodeSingleCommand = Schema.decodeUnknownOption(Schema.Struct({ ...Surroundings.fields, commands: Schema.Tuple([Schema.Union([Schema.Struct({ ...Surroundings.fields, command: Words }), Words])]), keepGoing: Schema.optionalKey(Schema.Boolean) }), { onExcessProperty: 'error' });
const decodeStatedOutputs = Schema.decodeUnknownOption(Schema.Struct({ outputs: Schema.Array(Schema.Unknown) }));

// --- [CACHE]

const createGraphMemory = (root?: string) => ({
    root,
    cores: operatingSystem.availableParallelism(),
    hashes: new Map<string, string | null>(),
    realpaths: new Map<string, string>(),
    globs: new Map<string, string>(),
    listings: new Map<string, Promise<readonly string[]>>(),
    installed: { stamps: new Map<string, string>(), hashes: new Map<string, string | null>(), read: new Map<string, InstalledFile>(), stores: new Map<string, PluginCache<InstalledFile>>() },
    commands: new Map<string, ReturnType<typeof getPackageManagerCommand>>(),
    tsconfigs: new Map<string, ReturnType<typeof extendedConfigs>>(),
    jsonCache: new ConfigCache(),
    bins: new Map<string, string | null>(),
    workspaces: new Map<string, WorkspacePatterns>(),
    closures: new Map<string, ReturnType<typeof implementation>>(),
    answers: new Map<string, Map<string, Effect.Effect<ReadonlyMap<string, Result.Result<unknown, Error>>, Error>>>(),
    imports: { scans: new Map<string, ReturnType<typeof scanImports>>(), targets: new Map<string, Map<string, Result.Result<string, string | undefined>>>(), manifests: new Map<string, Map<string, string | undefined>>(), walks: new Map<string, ImportResult>() },
});

const memory = () => activeGraph.getStore() ?? createGraphMemory();

const isInstalled = (path: string): boolean => path.split(sep).includes('node_modules');
const realpathMemo = (path: string): string => memory().realpaths.getOrInsertComputed(path, () => UndefinedOr.liftThrowable((f: string) => realpathSync(f))(path) ?? path);

const hashFileMemo = (path: string): string | null =>
    memory().hashes.getOrInsertComputed(path, () => {
        const stat = lstatSync(path, { throwIfNoEntry: false });
        return stat?.isDirectory() === true ? `${stat.mtimeMs}` : hashFile(path);
    });

const installedStore = (root: string) => NxWorkspace.dataDirectory(root, `${NxWorkspace.slug(NxWorkspace.ownManifest.name)}-installed.hash`);

const hashInstalled = (path: string, { root, installed } = memory()): string | null => {
    const real = realpathMemo(path);
    return installed.hashes.getOrInsertComputed(real, () => {
        const stat = statSync(real, { bigint: true, throwIfNoEntry: false });
        const identity = `${stat?.dev}-${stat?.ino}-${stat?.size}-${stat?.mtimeNs}`;
        const cached = stat?.isFile() === true && root !== undefined ? installed.stores.getOrInsertComputed(root, () => new PluginCache(installedStore(root))).get(real) : undefined;
        const hash = cached?.identity === identity ? cached.hash : hashFileMemo(real);
        (stat?.isFile() === true && hash !== null && cached?.identity !== identity ? [hash] : []).forEach((digest) => {
            installed.read.set(real, { identity, hash: digest });
        });
        return hash;
    });
};

const installedPath = (path: string) => {
    const real = realpathMemo(path);
    const stat = statSync(real, { throwIfNoEntry: false });
    const permits = (mode: number) => stat?.isFile() === true && Result.isSuccess(Result.try(() => accessSync(real, mode)));
    return { path, real, directory: stat?.isDirectory() === true, regular: stat?.isFile() === true, readable: permits(constants.R_OK), executable: permits(constants.X_OK) };
};

const stampTracked = Effect.fnUntraced(function* (workspaceRoot: string, entries: readonly Omit<StampTrackers, 'folders'>[]) {
    const mem = activeGraph.getStore() ?? createGraphMemory(workspaceRoot);
    const unhashed = Array.dedupe(entries.flatMap(Struct.get('sources'))).filter((glob) => !mem.globs.has(glob));
    const sources = Effect.promise(() => hashMultiGlobWithWorkspaceContext(workspaceRoot, unhashed.map(Array.of)));
    const listings = Effect.forEach(entries, ({ listings: l }) => Effect.forEach(l, (p) => Effect.promise(() => mem.listings.getOrInsertComputed(p, () => globWithWorkspaceContext(workspaceRoot, [p]))), { concurrency: 'unbounded' }), { concurrency: 'unbounded' });
    const [hashes, listed, whichMod] = yield* Effect.all([sources, listings, entries.some((e) => e.executables.length > 0) ? Effect.promise(() => import('which')) : Effect.undefined], { concurrency: 'unbounded' });
    Array.zip(unhashed, hashes).forEach(([glob, hash]) => {
        mem.globs.set(glob, hash);
    });
    const env = Array.sortWith(Record.toEntries(Record.filter(process.env, Predicate.isString)), ([name]) => name, Order.String);
    const names = Map.groupBy(env, ([name]) => name.toUpperCase());
    const select = Match.type<StampTrackers['environment'][number]>().pipe(
        Match.when(Predicate.isString, (name) => (name.endsWith('*') ? env.filter(([key]) => key.startsWith(name.slice(0, -1))) : [[name, process.env[name] ?? null] as const])),
        Match.orElse(({ ignoreCase }) => names.get(ignoreCase.toUpperCase()) ?? []),
    );
    const variables = Function.memoize((environment: StampTrackers['environment']) => hashObject(environment.flatMap(select)));
    const executable = (name: string) => {
        const path = isAbsolute(name) ? name : mem.bins.getOrInsertComputed(name, () => whichMod?.default.sync(name, { nothrow: true }) ?? null);
        const file = path === null ? undefined : installedPath(path);
        return [name, file, file?.executable === true && file.readable ? hashInstalled(file.real, mem) : null];
    };
    const binaries = new Map<string, ReturnType<typeof executable>>();
    return entries.map(({ sources: globs, installed, environment, executables }, i) => {
        const installedHash = mem.installed.stamps.getOrInsertComputed(hashArray([...installed]), () => hashObject(installed.map((path) => [path, realpathMemo(path), hashInstalled(path, mem)])));
        const bins = executables.length > 0 ? [hashObject(executables.map((name) => binaries.getOrInsertComputed(name, executable)))] : [];
        return hashArray([hashArray(globs.map((glob) => mem.globs.get(glob) ?? '')), hashArray((listed[i] ?? []).flat().toSorted()), installedHash, variables(environment), ...bins]);
    });
});

const publishCache = Effect.fnUntraced(function* <Entry>(path: string, generation: number, revise: (entries: Record.ReadonlyRecord<string, Entry>) => Record<string, Entry>) {
    const { NxRuntime } = yield* Effect.promise(() => import('#/runtime'));
    const write = Effect.sync(() => {
        const entries = revise(new PluginCache<Entry>(path).toSerializable().entries);
        new PluginCache(path, entries, Struct.keys(entries)).writeToDisk();
    }).pipe(Effect.when(Effect.sync(() => getDaemonClientEnvGeneration() === generation)));
    yield* NxRuntime.provide(NxRuntime.lock(`${path}.lock`).pipe(Effect.andThen(write)));
});

const publishInstalled = Effect.fnUntraced(function* (root: string, generation: number) {
    const { read } = memory().installed;
    const fresh = Object.fromEntries(read);
    read.clear();
    yield* Record.isEmptyRecord(fresh) ? Effect.void : publishCache<InstalledFile>(installedStore(root), generation, (entries) => ({ ...Record.filter(entries, (_, path) => existsSync(path)), ...fresh }));
});

const answerFiles = Effect.fnUntraced(function* <A, I>(workspaceRoot: string, { name, key, schema, files, tracks, answer }: Answers<A, I>) {
    const path = NxWorkspace.dataDirectory(workspaceRoot, `${NxWorkspace.slug(name)}-answers.hash`);
    const claims = memory().answers.getOrInsertComputed(hashArray([workspaceRoot, name, key]), () => new Map());
    const encode = Schema.encodeResult(schema);
    const decode = Schema.decodeUnknownResult(schema);
    const track = (value: A, file: string) => ({ sources: [], listings: [], installed: [], environment: [], executables: [], ...tracks(value, file) });

    const load = Effect.fnUntraced(function* (claimed: readonly string[]) {
        const generation = getDaemonClientEnvGeneration();
        const entry = new PluginCache<AnswerEntry>(path).get(workspaceRoot);
        const cachedAnswers: AnswerEntry['answers'] = entry?.key === key ? entry.answers : {};
        const stored = Array.filterMap(claimed, (file) =>
            Result.gen(function* () {
                const cached = yield* Result.fromOption(Record.get(cachedAnswers, file), Function.constVoid);
                const value = yield* decode(cached.answer);
                return { ...cached, file, tracked: track(value, file) };
            }),
        );
        const stamps = yield* stampTracked(workspaceRoot, stored.map(Struct.get('tracked')));
        const current = stored.filter(({ stamp }, index) => stamp === stamps[index]);
        const stale = Array.difference(claimed, current.map(Struct.get('file')));
        const answered: Record.ReadonlyRecord<string, Result.Result<A, Error>> = Array.isReadonlyArrayNonEmpty(stale)
            ? yield* Effect.flatMap(
                  Effect.promise(() => import('#/runtime')),
                  ({ NxRuntime }) => NxRuntime.provide(answer(stale)),
              )
            : {};
        const unanswered = Array.difference(stale, Record.keys(answered)).map((file) => [file, Result.fail(new Cause.NoSuchElementError(`${name} answered nothing for ${file}`))] as const);
        const results = [...Record.toEntries(answered), ...unanswered].map(([file, result]) => [file, Result.flatMap(result, (value) => Result.map(encode(value), (encoded) => ({ file, answer: encoded, tracked: track(value, file) })))] as const);
        const successes = Array.filterMap(results, ([, result]) => result);
        results
            .filter(([file]) => !claims.has(file))
            .forEach(([file]) => {
                claims.set(file, own);
            });
        const fresh = Record.fromEntries(Array.zipWith(successes, yield* stampTracked(workspaceRoot, successes.map(Struct.get('tracked'))), ({ file, answer: encoded }, stamp) => [file, { stamp, answer: encoded }] as const));
        const revise = (entries: Record.ReadonlyRecord<string, AnswerEntry>) => {
            const earlier = entries[workspaceRoot]?.key === key ? entries[workspaceRoot].answers : {};
            const answers = Record.filter({ ...earlier, ...fresh }, (_, file) => existsSync(join(workspaceRoot, file)));
            return { ...Record.filter(entries, (_, root) => existsSync(root)), [workspaceRoot]: { key, answers } };
        };
        yield* successes.length > 0 ? publishCache<AnswerEntry>(path, generation, revise) : Effect.void;
        return new Map<string, Result.Result<unknown, Error>>([...current.map(({ file, answer: encoded }) => [file, Result.succeed(encoded)] as const), ...results.map(([file, result]) => [file, Result.map(result, Struct.get('answer'))] as const)]);
    });

    const own: ReturnType<typeof load> = yield* Effect.suspend(() => {
        const claimed = files.filter((file) => claims.get(file) === own);
        const release = Effect.sync(() => {
            claimed.forEach((file) => {
                claims.delete(file);
            });
        });
        return load(claimed).pipe(Effect.tapCause(() => release));
    }).pipe(Effect.cached);

    const parts = yield* Effect.all(Array.dedupe(files.map((file) => claims.getOrInsert(file, own))), { concurrency: 'unbounded' });
    const resultsByFile = new Map(parts.flatMap((part) => [...part]));
    return new Map(files.flatMap((file) => Array.fromNullishOr(resultsByFile.get(file)).map((result): readonly [string, Result.Result<A, Error>] => [file, Result.flatMap(result, decode)])));
});

// --- [TARGETS]

const addCwd = <Entry extends object>(entries: readonly Entry[] = [], cwd?: string) => entries.map((entry) => (cwd === undefined || 'executor' in entry ? entry : { cwd, ...(Array.isArray(entry) ? { command: entry } : entry) }));
const describe = ({ description, help }: TargetDescription, example = {}): NonNullable<TargetConfiguration['metadata']> => ({ ...(description !== undefined && { description }), ...(help !== undefined && { help: { command: help, example } }) });
const extendDependencies = <A>(items: readonly A[]): (A | '...')[] => (items[0] === '...' ? [...items] : ['...', ...items]);
const isElsewhere = (platforms: readonly NodeJS.Platform[]): boolean => platforms.length > 0 && !platforms.includes(process.platform);
const technologyOf = (technology: string | null | undefined): { readonly technologies?: string[] } => (Predicate.isNotNullish(technology) ? { technologies: [technology] } : {});

const targetNames = (raw: unknown) => {
    const names = decodeNames(Record.filter(Predicate.isObject(raw) ? raw : {}, (_, option) => option.endsWith('TargetName')));
    return (verb: string, part?: string): string => [names[`${String.camelCase(verb)}TargetName`] ?? verb, ...Array.fromNullishOr(part)].join('--');
};

const platformsOf = (platformLists: readonly NonNullable<TargetRow['platforms']>[]) => {
    const platforms = Array.dedupe(platformLists.flat());
    return platformLists.every(Array.isReadonlyArrayNonEmpty) && platforms.length < NxWorkspace.Platform.literals.length ? platforms.toSorted() : [];
};

const quoteCommand = (cmd: unknown): unknown => {
    const w = Array.isArray(cmd) && cmd.every(Predicate.isString) ? cmd.map(quoteShellArg).join(' ') : cmd;
    return Predicate.hasProperty(w, 'command') ? Struct.evolve(w, { command: quoteCommand }) : w;
};

const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });

const singleCommand = (options: unknown) =>
    Option.map(decodeSingleCommand(options), ({ commands: [entry], keepGoing: _, ...shared }) => {
        const { env, ...ownOptions } = 'command' in entry ? entry : { command: entry };
        return { ...shared, ...ownOptions, ...((shared.env ?? env) !== undefined && { env: { ...shared.env, ...env } }) };
    });

const joinInputs = (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
    const [external, others] = Array.partition(inputs, (e) => (Predicate.hasProperty(e, 'externalDependencies') && Array.isArray(e.externalDependencies) ? Result.succeed(e.externalDependencies) : Result.fail(e)));
    return [...Array.dedupe(others), ...(external.length > 0 ? [{ externalDependencies: Array.dedupe(external.flat()) }] : [])];
};

const spreadTarget = (target: TargetConfiguration, shared: (option: string) => boolean = (option) => SPREAD_OPTION_KEYS.has(option)): TargetConfiguration => {
    const spread = (options: object) => Record.map({ ...options }, (value: unknown, option) => (shared(option) && Array.isArray(value) ? extendDependencies(value) : value));
    return {
        ...target,
        ...(target.dependsOn !== undefined && { dependsOn: extendDependencies(target.dependsOn) }),
        ...(target.inputs !== undefined && { inputs: extendDependencies(target.inputs) }),
        ...(target.outputs !== undefined && { outputs: extendDependencies(target.outputs) }),
        ...(Predicate.isObject(target.options) && { options: spread(target.options) }),
        ...(target.configurations !== undefined && { configurations: Record.map(target.configurations, (options: object) => spread(options)) }),
    };
};

const joinTargets = (earlier: TargetConfiguration, target: TargetConfiguration): TargetConfiguration => {
    const same = earlier.executor !== undefined && earlier.executor === target.executor;
    const next = mergeTargetConfigurations(same ? spreadTarget(target, Function.constTrue) : target, earlier, undefined, undefined, undefined, false);
    const technologies = Array.dedupe([...(earlier.metadata?.technologies ?? []), ...(target.metadata?.technologies ?? [])]);
    const descriptions = Array.dedupe([earlier, target].flatMap((described) => Array.fromNullishOr(described.metadata?.description)));
    return {
        ...next,
        ...(next.dependsOn !== undefined && { dependsOn: Array.dedupe(next.dependsOn) }),
        ...((technologies.length > 0 || descriptions.length > 0) && { metadata: { ...next.metadata, ...(technologies.length > 0 && { technologies }), ...(descriptions.length > 0 && { description: descriptions.join('. ') }) } }),
        ...(same && (earlier.parallelism === false || target.parallelism === false) && { parallelism: false }),
    };
};

// --- [IMPORTS]

const isDeclaration = (file: string) => (file.endsWith('.ts') ? basename(file).includes('.d.') : /\.d\.[cm]ts$/v.test(file));
const packageSpecifier = (specifier: string) => !/^(?:[#.\/]|file:)/v.test(specifier);

const manifestFor = (specifier: string, from: string) =>
    memory()
        .imports.manifests.getOrInsertComputed(from, () => new Map())
        .getOrInsertComputed(specifier, () => NxWorkspace.findManifest(specifier, from));

const moduleGlobs = (folders: readonly string[], files: readonly string[]) => {
    const roots = Array.dedupe(folders);
    return [
        ...roots.map((folder) => posix.join(escapeGlob(folder), '**/*')),
        ...Array.dedupe(files)
            .filter((path) => !roots.some((folder) => NxWorkspace.isContained(posix.relative(folder, path))))
            .map(escapeGlob),
    ];
};

const scanImports = (path: string) => {
    const script = (text: string) => {
        const direct = new Set<string | undefined>();
        const dynamic = new Set<string | undefined>();
        const capture = (target: Set<string | undefined>, source: Argument | null | undefined, live = true) => {
            const template = source?.type === 'TemplateLiteral' && source.expressions.length === 0 ? source.quasis[0]?.value.cooked : undefined;
            const name = source?.type === 'Literal' ? source.value : template;
            target.add(live && Predicate.isString(name) ? name : undefined);
        };
        const requires = (node: Expression) => node.type === 'Identifier' && node.name === 'require';
        new Visitor({
            ImportDeclaration: ({ source, importKind }) => capture(direct, source, importKind !== 'type'),
            ExportNamedDeclaration: ({ source, exportKind }) => capture(direct, source, exportKind !== 'type'),
            ExportAllDeclaration: ({ source, exportKind }) => capture(direct, source, exportKind !== 'type'),
            TSImportEqualsDeclaration: ({ moduleReference, importKind }) => capture(direct, moduleReference.type === 'TSExternalModuleReference' ? moduleReference.expression : undefined, importKind !== 'type'),
            CallExpression: (node) => {
                const { callee } = node;
                const resolves = callee.type === 'MemberExpression' && !callee.computed && callee.property.name === 'resolve' && (requires(callee.object) || (callee.object.type === 'MetaProperty' && callee.object.meta.name === 'import'));
                capture(direct, node.arguments[0], requires(callee) || resolves);
            },
            ImportExpression: ({ source }) => capture(dynamic, source),
        }).visit(parseSync(path, text, { preserveParens: false }).program);
        return { staticImportExpressions: direct, dynamicImportExpressions: dynamic };
    };
    const readScript = () =>
        Result.try(() => readFileSync(path, 'utf-8')).pipe(
            Result.map(script),
            Result.orElse((error) => (Predicate.hasProperty(error, 'code') && error.code === 'ENOENT' ? Result.succeed(undefined) : Result.fail(error))),
            Result.getOrThrow,
        );
    const scan = SCRIPT.test(path) ? readScript : () => findImports({ [NxWorkspace.ownManifest.name]: [path] })[0];
    const row = isDeclaration(path) ? undefined : scan();
    const runtime = (names: Iterable<string | undefined> = []) => Array.filter(names, (name): name is string => name !== undefined && !isDeclaration(name));
    return { static: runtime(row?.staticImportExpressions), dynamic: runtime(row?.dynamicImportExpressions) };
};

const resolveImports = (from: string, follows: (path: string) => boolean) => {
    const { scans, targets } = memory().imports;
    const scan = scans.getOrInsertComputed(from, scanImports);
    const modules = targets.getOrInsertComputed(from, () => new Map());
    const require = createRequire(from);
    const [resolved, missing] = Array.partition(
        Array.dedupe([...scan.static, ...scan.dynamic])
            .filter((s) => !isBuiltin(s) && (!packageSpecifier(s) || Option.exists(Option.fromUndefinedOr(manifestFor(s, from)), (m) => follows(m) || follows(realpathMemo(m)))))
            .map((s) => modules.getOrInsertComputed(s, () => Result.try({ try: () => require.resolve(s), catch: () => manifestFor(/^[#.]/v.test(s) ? pathToFileURL(from).href : s, from) }))),
        Function.identity,
    );
    return { modules: resolved.filter((file) => isAbsolute(file) && !isDeclaration(file) && follows(file)), missing: missing.filter(Predicate.isNotUndefined).map(realpathMemo).filter(follows) };
};

const imports = (input: { readonly workspaceRoot: string; readonly file?: string; readonly files?: readonly string[]; readonly specifiers?: readonly string[]; readonly follow?: boolean | ((path: string) => boolean); readonly exclude?: string }): ImportResult => {
    const walk = () => {
        const { workspaceRoot, file, files = [], specifiers = [], follow = false, exclude } = input;
        const entryFiles = Array.dedupe([...Array.fromNullishOr(file), ...files].map((path) => resolve(workspaceRoot, path)));
        const realRoot = realpathMemo(workspaceRoot);
        const isSource = (path: string) => NxWorkspace.isWorkspacePath(path) && (exclude === undefined || !NxWorkspace.isContained(posix.relative(exclude, path)));
        const follows = Predicate.isFunction(follow) ? follow : (path: string) => isSource(NxWorkspace.relativize(workspaceRoot, path)) || isSource(NxWorkspace.relativize(realRoot, realpathMemo(path)));
        const resolved = new Map<string, ReturnType<typeof resolveImports>>();
        const scannedFiles = follow === false ? entryFiles : Traversal.from(entryFiles, (path) => resolved.getOrInsertComputed(path, (from) => resolveImports(from, follows)).modules);
        const edges = resolved
            .entries()
            .flatMap(([from, { modules }]) => modules.map((to) => [from, to] as const))
            .toArray();
        const folders = Array.dedupe(resolved.values().flatMap(({ missing }) => missing.map((manifest) => dirname(manifest))));
        const locate = (specifier: string, from: string) => Array.fromNullishOr(manifestFor(specifier, from)).map((manifest) => ({ manifest, real: realpathMemo(manifest), specifier }));
        const readProject = (real: string) => {
            const { name, dependencies, optionalDependencies } = readJsonFile<PackageJson>(real);
            return { project: { name, root: posix.dirname(NxWorkspace.relativize(realRoot, real)) }, references: follow === false ? Record.keys({ ...dependencies, ...optionalDependencies }).flatMap((dependency) => locate(dependency, real)) : [] };
        };
        const projects = new Map<string, ReturnType<typeof readProject>>();
        const members = (references: ReturnType<typeof locate>) =>
            Array.dedupe(references.map(Struct.get('real')))
                .filter((path) => NxWorkspace.isWorkspacePath(NxWorkspace.relativize(realRoot, path)))
                .map((path) => projects.getOrInsertComputed(path, readProject));
        const resolvePkgs = (imported: readonly (readonly [string, string])[]): PackageClosure => {
            const direct = imported.filter(([s]) => !isBuiltin(s) && !/^[#.]/v.test(s)).flatMap(([s, from]) => locate(s, from));
            const roots = members(direct);
            const reached = follow === false ? Traversal.from(roots, (member) => members(member.references)) : roots;
            const references = follow === false ? [...direct, ...reached.flatMap(Struct.get('references'))] : direct;
            const packages = references.filter(({ real }) => !projects.has(real) && isInstalled(real)).map(({ specifier, real }) => (packageSpecifier(specifier) ? getPackageNameFromImportPath(specifier) : readJsonFile<PackageJson>(real).name));
            return { workspace: reached.map(Struct.get('project')), packages: Array.dedupe(packages), installed: Array.dedupe(references.map(Struct.get('manifest')).filter(isInstalled)) };
        };
        const { scans } = memory().imports;
        const scanned = scannedFiles.map((from) => [from, scans.getOrInsertComputed(from, scanImports)] as const);
        const seedFrom = entryFiles[0] ?? join(workspaceRoot, 'package.json');
        const staticEdges = [...specifiers.map((s) => [s, seedFrom] as const), ...scanned.flatMap(([from, f]) => f.static.map((s) => [s, from] as const))];
        const dynamicEdges = scanned.flatMap(([from, f]) => f.dynamic.map((s) => [s, from] as const));
        const requested = follow === false ? staticEdges : [...staticEdges, ...dynamicEdges];
        const closure = resolvePkgs(requested);
        const dynamic = dynamicEdges.flatMap(([s, from]) => {
            const dependency = resolvePkgs([[s, from]]);
            return Array.take(dependency.workspace, 1).map(({ name }) => ({ name, ...dependency }));
        });
        const manifests = follow === true ? Array.dedupe([...projects.keys(), ...Array.dedupe(requested.flatMap(([specifier, from]) => (specifier.startsWith('#') ? [from] : []))).flatMap((from) => Array.fromNullishOr(manifestFor(pathToFileURL(from).href, from)).map(realpathMemo))]) : [];
        return { files: scannedFiles, folders, manifests, edges, ...closure, dynamic };
    };
    const cachedWalk = () => (Predicate.isFunction(input.follow) ? walk() : memory().imports.walks.getOrInsertComputed(hashObject(input), walk));
    return activeGraph.getStore() === undefined ? activeGraph.run(createGraphMemory(), cachedWalk) : cachedWalk();
};

const executors = ({ executor, options }: { readonly executor?: unknown; readonly options?: unknown }): readonly string[] => [
    ...(Predicate.isString(executor) && !executor.startsWith('nx:') ? [executor] : []),
    ...(Predicate.hasProperty(options, 'commands') && Array.isArray(options.commands) ? options.commands.filter(Predicate.isObject).flatMap(executors) : []),
    ...(Predicate.hasProperty(options, 'generators') && Array.isArray(options.generators) ? options.generators.flatMap((generator) => (Predicate.hasProperty(generator, 'module') && Predicate.isString(generator.module) ? [generator.module] : [])) : []),
];

const implementation = ({ workspaceRoot, specifier, isProject }: { readonly workspaceRoot: string; readonly specifier: string; readonly isProject: (root: string) => boolean }): Pick<ImportResult, 'files' | 'folders' | 'packages' | 'installed'> => {
    const [provider, name] = specifier.includes(':') ? parseExecutor(specifier) : [specifier, undefined];
    const realRoot = realpathMemo(workspaceRoot);
    const registration = manifestFor(provider, join(workspaceRoot, 'package.json'));
    const manifest = UndefinedOr.map(registration, realpathMemo);
    const packageJson = UndefinedOr.map(manifest, (path) => readJsonFile<PackageJson>(path));
    const home = manifest !== undefined && Predicate.and(NxWorkspace.isWorkspacePath, isProject)(NxWorkspace.relativize(realRoot, dirname(manifest))) ? manifest : undefined;
    const listed = home !== undefined && name !== undefined && packageJson?.executors !== undefined ? join(dirname(home), packageJson.executors) : undefined;
    const definition = listed === undefined || name === undefined ? undefined : readJsonFile<ExecutorsJson>(listed).executors?.[name];
    const folders = listed !== undefined && definition !== undefined && !Predicate.isString(definition) ? [dirname(join(dirname(listed), definition.schema))] : [];
    const entries = home !== undefined && name === undefined ? [CodegenModule.resolve(workspaceRoot, specifier)] : folders.flatMap((folder) => readdirSync(folder, { recursive: true, withFileTypes: true }).flatMap((entry) => (entry.isFile() ? [join(entry.parentPath, entry.name)] : [])));
    const external = home === undefined && manifest !== undefined && isInstalled(manifest) && String.isNonEmpty(packageJson?.version ?? '') ? [packageSpecifier(provider) ? getPackageNameFromImportPath(provider) : (packageJson?.name ?? provider)] : [];
    const read = entries.length === 0 ? { files: [], folders: [], packages: external, manifests: [], installed: [] } : imports({ workspaceRoot, files: entries, follow: true });
    const manifests = name === undefined ? [...read.manifests, ...(home !== undefined && packageSpecifier(provider) ? [home] : [])] : [];
    return {
        folders: [...folders, ...read.folders].map((folder) => NxWorkspace.relativize(realRoot, folder)),
        files: [...read.files, ...manifests].map((file) => NxWorkspace.relativize(realRoot, file)),
        packages: read.packages,
        installed: name === undefined ? [...Array.fromNullishOr(registration).filter(isInstalled), ...read.installed] : [],
    };
};

// --- [CONFIGS]

const hasConfig = (folder: string, tool: string): boolean => CONFIG_EXTENSIONS.some((ext) => existsSync(join(folder, `${tool}.config.${ext}`)));

const extendedConfigs = (tsconfig: string, workspaceRoot: string): { readonly read: ReadonlyMap<string, unknown>; readonly paths: readonly string[]; readonly workspace: readonly string[]; readonly presets: readonly { readonly hash: string; readonly plugins: unknown }[] } => {
    const { tsconfigs, jsonCache } = memory();
    return tsconfigs.getOrInsertComputed(resolve(workspaceRoot, tsconfig), (entry) => {
        const load: (id: '@nx/js/internal') => { readonly walkTsconfigExtendsChain: typeof walkTsconfigExtendsChain } = createRequire(import.meta.url);
        const read = new Map<string, unknown>();
        load('@nx/js/internal').walkTsconfigExtendsChain(
            entry,
            (path, raw) => {
                read.set(path, raw);
                return 'continue';
            },
            { jsonCache },
        );
        const unreadable = [...jsonCache.unreadable];
        jsonCache.unreadable.clear();
        const candidates = read.entries().flatMap(([path, json]) =>
            (Predicate.hasProperty(json, 'extends') ? Array.ensure(json.extends) : [])
                .filter(Predicate.isString)
                .map((base) => base.replaceAll('\\', '/'))
                .flatMap((base) => {
                    const files = (folder: string) => {
                        const file = resolve(folder, base);
                        return read.has(file) || file.endsWith('.json') ? [file] : [file, `${file}.json`];
                    };
                    const packages = () => {
                        const name = getPackageNameFromImportPath(base);
                        const require = createRequire(path);
                        const folders = (require.resolve.paths(base) ?? []).filter((folder) => NxWorkspace.isContained(relative(workspaceRoot, folder)));
                        const resolved = folders.length > 1 ? UndefinedOr.liftThrowable(require.resolve)(base) : undefined;
                        const [nearer, matched] = Array.span(folders, (folder) => resolved === undefined || !read.has(resolved) || !NxWorkspace.isContained(relative(realpathMemo(join(folder, name)), resolved)));
                        return [...nearer, ...Array.take(matched, 1)].flatMap((folder) => [join(folder, name, 'package.json'), ...files(folder)]);
                    };
                    return isRelativePath(base) || isAbsolute(base) ? files(dirname(path)) : packages();
                }),
        );
        const [workspace, installed] = Array.partition(read.keys(), (path) => Result.liftPredicate(NxWorkspace.relativize(workspaceRoot, path), NxWorkspace.isWorkspacePath, () => path));
        const manifests = Array.flatMapNullishOr(installed, (path) => manifestFor(pathToFileURL(path).href, path));
        const presets = installed
            .map((path) => read.get(path))
            .filter(Predicate.isObject)
            .map((config) => {
                const options = config['compilerOptions'];
                const compilerOptions = Predicate.isObject(options) ? options : Record.empty<string, unknown>();
                return { hash: hashObject({ ...Struct.omit(config, ['files', 'include', 'exclude']), compilerOptions: Struct.omit(compilerOptions, ['plugins']) }), plugins: compilerOptions['plugins'] };
            });
        return { read, paths: Array.dedupe(Iterator.concat(read.keys(), unreadable, manifests, candidates)), workspace, presets };
    });
};

const configInputs = (spec: { readonly workspaceRoot: string; readonly root: string; readonly input: string; readonly loaded: readonly string[]; readonly packages: readonly string[]; readonly folders?: readonly string[]; readonly tsconfigs?: readonly string[]; readonly codegen?: string }) => {
    const { workspaceRoot, root, input, loaded, packages, folders = [root], codegen } = spec;
    const present = (file: string) => existsSync(join(workspaceRoot, file));
    const probes = Array.dedupe(folders)
        .filter(NxWorkspace.isWorkspacePath)
        .map((folder) =>
            Array.span(
                NxWorkspace.ancestorsOrSelf(folder).map((path) => posix.join(path, 'tsconfig.json')),
                (path) => !present(path),
            ),
        );
    const entries = [...(spec.tsconfigs ?? []), ...probes.flatMap(([, paths]) => Array.take(paths, 1))];
    const walks = Array.dedupe(entries.map((path) => resolve(workspaceRoot, path))).map((path) => extendedConfigs(path, workspaceRoot));
    const [workspace, installed] = Array.partition(Array.dedupe(walks.flatMap(Struct.get('paths'))), (file) => Result.liftPredicate(NxWorkspace.relativize(workspaceRoot, file), NxWorkspace.isWorkspacePath, () => file));
    const hashes = walks.flatMap(({ presets }) => presets.map(Struct.get('hash')));
    const externalNodes = Record.fromIterableWith(hashes.length === 0 ? [] : [hashArray(hashes)], (version) => {
        const name = `tsconfig:${version}`;
        return [name, { name, type: 'tsconfig', data: { packageName: name, version } }] as const;
    });
    const outside = (path: string) => NxWorkspace.isWorkspacePath(path) && posix.dirname(path) !== root;
    const tsJson = Array.difference(Array.dedupe(walks.flatMap(Struct.get('workspace'))), Array.fromNullishOr(ROOT_CONFIGS.find(present)))
        .filter(outside)
        .map((path) => ({ json: NxWorkspace.fileset(path), fields: ['compilerOptions'], excludeFields: ['compilerOptions.plugins'] }));
    const inputs = [`^${input}`, ...loaded.filter(outside).map((path) => NxWorkspace.fileset(path)), ...tsJson, ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/!(*.tsbuildinfo)', transitive: true }]), { externalDependencies: [...packages, ...Record.keys(externalNodes)] }];
    const tsconfigs = Array.dedupe([...ROOT_CONFIGS, ...probes.flatMap(([missing]) => missing), ...workspace]);
    return { dependsOn: codegen === undefined ? [] : [codegen, `^${codegen}`], inputs, tsconfigs, installed, externalNodes };
};

// --- [PLUGIN]

const isPluginEnabled = (name: string): boolean => {
    const enabled = (process.env['NX_ENABLED_PLUGINS'] ?? '').split(',').map(String.trim).filter(String.isNonEmpty);
    return enabled.length === 0 || [name, NxWorkspace.slug(name), name.replace(/^(?:@[^\/]+\/)?nx-/v, '')].some((alias) => enabled.includes(alias));
};

const toEffect = <A>(v: MaybeAsync<A>): Effect.Effect<A, Error> => (Effect.isEffect(v) ? Effect.promise(() => import('#/runtime')).pipe(Effect.flatMap(({ NxRuntime }) => NxRuntime.provide(v))) : Effect.promise(() => Promise.resolve(v)));

const makePluginContext = <Options>(
    options: Options,
    { context, files, pluginName, targetName, isProject }: { readonly context: CreateNodesContext; readonly files: readonly string[]; readonly pluginName: string; readonly targetName: ReturnType<typeof targetNames>; readonly isProject: (root: string) => boolean },
    host: { readonly cores: number; readonly parallel: number; readonly cacheRoot: string; readonly read: Set<'cores' | 'parallel'>; readonly commands: () => ReturnType<typeof getPackageManagerCommand> },
) => {
    const { workspaceRoot } = context;
    const declaredNames = new Map<string, Option.Option<string>>();
    const documents = new Map<string, Option.Option<unknown>>();
    const readDocument = Option.liftThrowable(readJsonFile);
    const readJson = <A>(file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.flatMap(documents.getOrInsertComputed(resolve(workspaceRoot, file), readDocument), Schema.decodeUnknownOption(schema));
    const readStated = <A>(root: string, schema: Schema.Decoder<A, never>): readonly A[] => Array.getSomes([Option.flatMap(readJson(posix.join(root, 'package.json'), PackageSettings), ({ nx }) => Schema.decodeUnknownOption(schema)(nx)), readJson(posix.join(root, 'project.json'), schema)]);
    const readLimits = (root: string) => Option.getOrElse(readJson(posix.join(root, 'package.json'), Limits), () => EMPTY_MANIFEST);
    const readProjectName = (root: string, fallback?: string): string => {
        const dir = NxWorkspace.normalizeRoot(root);
        const name = declaredNames.getOrInsertComputed(dir, () =>
            Array.last(readStated(dir, ProjectName)).pipe(
                Option.orElse(() => readJson(posix.join(dir, 'package.json'), ProjectName)),
                Option.map(Struct.get('name')),
            ),
        );
        return Option.getOrElse(name, () => fallback ?? (dir === '.' ? basename(workspaceRoot) : posix.basename(dir)));
    };
    const inputOf = (root: string): 'production' | 'default' => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default');
    const resolveOutput = (template: string, root: string, projectName?: string) => NxWorkspace.normalizeRoot(interpolate(normalizePath(template).replace(/^\/+/v, ''), { workspaceRoot: '.', projectRoot: NxWorkspace.normalizeRoot(root), projectName: projectName ?? readProjectName(root) })).replace(/^\/+/v, '');
    const codegen = targetName('codegen');
    const realRoot = realpathMemo(workspaceRoot);
    const platform = `${process.platform}${process.arch}`;
    const platformInput = { runtime: `echo ${platform}` };
    return {
        ...context,
        options,
        cacheRoot: host.cacheRoot,
        get cores(): number {
            host.read.add('cores');
            return host.cores;
        },
        get parallel(): number {
            host.read.add('parallel');
            return host.parallel;
        },
        configFiles: files,
        pluginName,
        isProject,
        namedInput: inputOf,
        readJson,
        readProjectName,
        resolveOutput,
        commands: host.commands,
        executor: (n: string) => `${pluginName}:${n}`,
        nxExecutor: (n: string) => `${NxWorkspace.ownManifest.name}:${n}`,
        targetName,
        relativize: (abs: string) => NxWorkspace.relativize(workspaceRoot, abs),
        readDeclaredTargets: (root: string) => Array.reduce(readStated(root, ProjectTargets), Record.empty<string, unknown>(), (merged, { targets }) => ({ ...merged, ...targets })),
        readProjectSettings: (root: string) => {
            const { os, ...sections } = readLimits(root);
            const settings = readStated(root, ProjectSettings);
            const platforms = settings.flatMap(({ metadata }) => metadata.platforms);
            return {
                ...sections,
                host: settings.findLast(({ metadata }) => metadata.host !== undefined)?.metadata.host,
                platforms: Array.intersection(NxWorkspace.platforms(os), platforms.length > 0 ? platforms : NxWorkspace.Platform.literals),
                implicitDependencies: Array.dedupe(settings.flatMap(Struct.get('implicitDependencies'))).filter((name) => !name.startsWith('!')),
            };
        },
        codegenModuleAt: (root: string) => Option.liftPredicate(`./${posix.join(root, CodegenModule.file)}`, (path) => existsSync(join(workspaceRoot, path))).pipe(Option.map((module) => ({ module }))),
        codegen: Effect.fnUntraced(function* ({
            root,
            technology,
            dependsOn = [`^${codegen}`],
            inputs = [],
            ...generator
        }: Pick<TargetRow, 'technology'> & typeof CodegenModule.Module.Type & Pick<TargetConfiguration, 'dependsOn' | 'inputs'> & { readonly root: string }): Effect.fn.Return<{ readonly row: TargetRow } & Pick<StampTrackers, 'sources' | 'installed'>, Error> {
            const home = NxWorkspace.normalizeRoot(root);
            const manifest = join(workspaceRoot, home, 'package.json');
            const { outputs, sources, binaries } = yield* evaluate({ module: import.meta.resolve('#/codegen-module'), reply: CodegenModule.Description, source: { workspaceRoot, file: NxWorkspace.relativize(workspaceRoot, CodegenModule.resolve(workspaceRoot, generator.module)) }, task: { generators: [generator] } });
            const packages = sources.filter((source) => 'package' in source);
            const tasks = sources.filter((source) => 'target' in source);
            const { os, ...sections } = readLimits(home);
            const paths = Array.dedupe(sources.flatMap((source) => ('file' in source ? [join(realRoot, home, source.file)] : [])));
            const directory = Filter.fromPredicate((path: string) => statSync(path, { throwIfNoEntry: false })?.isDirectory() === true);
            const [folders, explicit] = Array.partition(paths, directory);
            const trees = new Map<string, { readonly modules: readonly string[]; readonly links: readonly string[] }>();
            const roots = Traversal.from(folders.map(realpathMemo), (folder) => {
                const entries = readdirSync(folder, { recursive: true, withFileTypes: true });
                const modules = entries.filter((entry) => entry.isFile() && SCRIPT.test(entry.name)).map((entry) => join(entry.parentPath, entry.name));
                const [nested, links] = Array.partition(
                    entries.filter((entry) => entry.isSymbolicLink()).map((entry) => realpathMemo(join(entry.parentPath, entry.name))),
                    directory,
                );
                trees.set(folder, { modules, links });
                return nested;
            });
            const physical = [...explicit.map(realpathMemo), ...trees.values().flatMap(Struct.get('links'))];
            const read = imports({ workspaceRoot, files: [...trees.values().flatMap(Struct.get('modules')), ...physical.filter((file) => SCRIPT.test(file))], follow: true });
            const installed =
                binaries.length === 0
                    ? []
                    : NxWorkspace.dependencyNames(sections).flatMap((name) =>
                          Array.fromNullishOr(manifestFor(name, manifest))
                              .filter((manifestPath) => isInstalled(realpathMemo(manifestPath)))
                              .map((manifestPath) => {
                                  const pkg = readJsonFile<PackageJson>(manifestPath);
                                  const commands = Predicate.isString(pkg.bin) ? [posix.basename(pkg.name)] : Record.keys(pkg.bin ?? {});
                                  return { name, commands, peers: Record.keys(pkg.peerDependencies ?? {}), manifestPath };
                              }),
                      );
            const tools = installed.filter(({ commands }) => commands.some((bin) => binaries.includes(bin)));
            const required = new Set(tools.flatMap(({ name, peers }) => [name, ...peers]));
            const opaque = binaries.some((bin) => !tools.some(({ commands }) => commands.includes(bin)));
            const toolInputs = installed.map(Struct.get('name')).filter((name) => opaque || required.has(name) || name.startsWith('@types/'));
            const relativePath = (file: string) => NxWorkspace.relativize(realRoot, file);
            const tracked = moduleGlobs([...folders, ...roots, ...read.folders].map(relativePath), [...explicit, ...physical, ...read.files, ...read.manifests].map(relativePath));
            return {
                row: {
                    name: codegen,
                    platforms: NxWorkspace.platforms(os),
                    ...(technology !== undefined && { technology }),
                    target: {
                        executor: `${NxWorkspace.ownManifest.name}:codegen`,
                        cache: true,
                        options: { generators: [generator] },
                        dependsOn: [...dependsOn, ...Array.dedupe(tasks.map(({ project, target }) => ({ projects: [project], target })))],
                        inputs: joinInputs([
                            ...inputs,
                            ...packages.flatMap(Struct.get('inputs')),
                            ...tracked.map((path) => posix.join('{workspaceRoot}', path)),
                            ...(os.length > 0 || packages.some(({ system }) => system === undefined) ? [platformInput] : []),
                            ...sources.flatMap((source) => ('project' in source && !('target' in source) ? [{ input: 'default', projects: [source.project] }] : [])),
                            ...tasks.map(({ output = '*' }) => ({ dependentTasksOutputFiles: `**/${output}` })),
                            { externalDependencies: [...read.packages, ...toolInputs] },
                        ]),
                        outputs: outputs.map(CodegenModule.template),
                        metadata: { description: `Generates ${outputs.join(', ')}`, ...(binaries.length > 0 && { binaries }) },
                    },
                },
                sources: tracked,
                installed: [...read.installed, ...installed.map(Struct.get('manifestPath'))],
            };
        }),
        env: (n: string) => Option.liftPredicate(process.env[n] ?? '', String.isNonEmpty),
        answers: <A, I>(spec: Answers<A, I>) => answerFiles(workspaceRoot, spec),
        glob: (globs: readonly string[], exclude: readonly string[] = []) =>
            Effect.forEach(globs, (p) => Effect.tryPromise({ try: () => globWithWorkspaceContext(workspaceRoot, [p, ...exclude.map((i) => (i.startsWith('!') ? i : `!${i}`))]), catch: (c) => new Cause.UnknownError(c, `workspace glob ${p}`) }), { concurrency: 'unbounded' }),
        platformInput,
        browserInputs: [...('browser' in (context.nxJsonConfiguration.namedInputs ?? {}) ? ['browser'] : []), process.platform === 'linux' ? platformInput : { runtime: `echo ${platform} ${operatingSystem.release()}` }],
        pack: (root: string, a: Pick<TargetConfiguration, 'syncGenerators'> & { readonly name: string; readonly outputPath: string; readonly projectName?: string; readonly dependsOn: readonly string[]; readonly metadata: NonNullable<TargetConfiguration['metadata']> }): TargetRow => {
            const folder = resolveOutput(a.outputPath, root, a.projectName);
            const inp = inputOf(root);
            return {
                verb: 'pack',
                release: true,
                target: {
                    executor: `${NxWorkspace.ownManifest.name}:pack`,
                    cache: true,
                    dependsOn: [...a.dependsOn],
                    ...Struct.pick(a, ['syncGenerators']),
                    inputs: [inp, { dependentTasksOutputFiles: '**/*' }],
                    outputs: [NxWorkspace.fileset(posix.join(folder, a.name))],
                    options: { outputPath: folder, name: a.name },
                    metadata: a.metadata,
                },
            };
        },
        install: ({ dependsOn, ...row }: Pick<TargetConfiguration, 'syncGenerators'> & { readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly options?: object; readonly metadata: NonNullable<TargetConfiguration['metadata']> }): TargetRow => ({
            verb: 'install',
            local: true,
            target: { executor: `${pluginName}:install`, dependsOn: [...dependsOn], inputs: [{ dependentTasksOutputFiles: '**/*' }], parallelism: false, ...row },
        }),
        publish: (
            row: TargetDescription &
                Pick<TargetConfiguration, 'weight'> & { readonly dependsOn?: readonly string[]; readonly files?: readonly string[] } & (
                    | { readonly executor?: never; readonly options: (typeof releasePublishExecutor)['options']['Encoded'] }
                    | { readonly executor: string; readonly options: object; readonly credentials: readonly string[] }
                ),
        ): TargetRow => ({
            ...Struct.pick(row, ['technology']),
            name: RELEASE_PUBLISH,
            target: {
                ...Struct.pick(row, ['weight']),
                executor: row.executor ?? `${NxWorkspace.ownManifest.name}:release-publish`,
                dependsOn: [`^${RELEASE_PUBLISH}`, ...(row.dependsOn ?? [])],
                ...(row.files !== undefined && { inputs: row.files.map((g) => ({ dependentTasksOutputFiles: g })) }),
                options: row.options,
                configurations: { release: {} },
                metadata: { ...describe(row, { options: { dryRun: true } }), credentials: (row.executor === undefined ? row.options.credentials : row.credentials) ?? [] },
            },
        }),
        upgrade: (
            row: TargetDescription &
                Pick<TargetConfiguration, 'parallelism' | 'weight'> & { readonly dependsOn?: NonNullable<TargetConfiguration['dependsOn']>; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly options: Pick<(typeof upgradeExecutor)['options']['Encoded'], 'commands'> & { readonly cwd?: string } },
        ): TargetRow => ({
            ...Struct.pick(row, ['technology']),
            verb: 'upgrade',
            target: {
                executor: `${NxWorkspace.ownManifest.name}:upgrade`,
                ...(row.dependsOn !== undefined && { dependsOn: [...row.dependsOn] }),
                ...Struct.pick(row, ['parallelism', 'weight']),
                inputs: [...row.inputs],
                options: { commands: addCwd(row.options.commands, row.options.cwd) },
                metadata: describe(row, { options: { dryRun: true } }),
            },
        }),
    };
};

const Plugin = Object.assign(
    <Options, Encoded>(spec: {
        readonly name?: string;
        readonly module: string;
        readonly glob: string;
        readonly options: Schema.Codec<Options, Encoded>;
        readonly technology?: string;
        readonly cleanSharedCache?: (root: string, exec: string) => CleanContribution;
        readonly versionActions?: string | true;
        readonly dependencies?: true | ((context: CreateDependenciesContext) => MaybeAsync<readonly RawProjectGraphDependency[]>);
        readonly hooks?: {
            readonly preTasksExecution?: (options: Options, context: Parameters<PreTasksExecution>[1] & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>;
            readonly postTasksExecution?: (options: Options, context: Parameters<PostTasksExecution>[1] & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>;
        };
        readonly nodes: (missed: Array.NonEmptyReadonlyArray<string>, context: PluginContext<Options>) => MaybeAsync<(file: string) => MaybeAsync<NodeResult | undefined>>;
    }): NxPlugin<Encoded & TargetNames> => {
        const decodeOptions = Schema.decodeUnknownSync(spec.options);
        const pluginName = spec.name ?? NxWorkspace.readPackageManifest(spec.module).name;
        const versionActions = spec.versionActions === true ? `${pluginName}/version-actions` : spec.versionActions;
        const loadedDigests = new Map<string, string>();
        const inferredEdges = new Map<string, readonly RawProjectGraphDependency[]>();
        const dependencyKey = (root: string, options: (Encoded & TargetNames) | undefined) => hashObject([root, options ?? {}]);
        const { dependencies } = spec;

        const createDependencies: CreateDependencies<Encoded & TargetNames> | undefined =
            dependencies === undefined
                ? undefined
                : (raw, context: CreateDependenciesContext) => {
                      const { externalNodes = {}, fileMap, projects, workspaceRoot } = context;
                      const names = createProjectRootMappingsFromProjectConfigurations(projects);
                      const findNode = (reference: string) => Option.orElse(Option.fromUndefinedOr(names.get(reference)), () => Option.liftPredicate(reference, (id) => id in projects || id in externalNodes));
                      const mapped = (inferredEdges.get(dependencyKey(workspaceRoot, raw)) ?? []).flatMap((e) =>
                          Option.all({ source: findNode(e.source), target: findNode(e.target) }).pipe(
                              Option.map(({ source, target }): RawProjectGraphDependency =>
                                  e.type === DependencyType.static && e.sourceFile !== undefined && fileMap.projectFileMap[source]?.some(({ file }) => file === e.sourceFile) !== true ? { source, target, type: DependencyType.implicit } : { ...e, source, target },
                              ),
                              Option.toArray,
                          ),
                      );
                      return dependencies === true || !isPluginEnabled(pluginName) ? Promise.resolve(mapped) : Effect.runPromise(toEffect(dependencies(context))).then((extra) => [...mapped, ...extra]);
                  };

        const hook =
            <Context>(run: (options: Options, context: Context & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>) =>
            (raw: (Encoded & TargetNames) | undefined, context: Context) =>
                isPluginEnabled(pluginName) ? Effect.runPromise(toEffect(run(decodeOptions(raw ?? {}), { ...context, targetName: targetNames(raw) }))) : Promise.resolve();

        const runNodes = Effect.fnUntraced(function* (files: Array.NonEmptyReadonlyArray<string>, raw: (Encoded & TargetNames) | undefined, context: CreateNodesContext) {
            const { workspaceRoot } = context;
            const targetName = targetNames(raw);
            const cachePrefix = NxWorkspace.dataDirectory(workspaceRoot, NxWorkspace.slug(pluginName));
            const envGen = getDaemonClientEnvGeneration();
            const cachePath = `${cachePrefix}.hash`;
            const graph = memory();
            const host = {
                cores: graph.cores,
                parallel: NxWorkspace.parallel(),
                cacheRoot: NxWorkspace.cacheRoot(workspaceRoot, context.nxJsonConfiguration),
                read: new Set<'cores' | 'parallel'>(),
                commands: () => graph.commands.getOrInsertComputed(workspaceRoot, (root) => getPackageManagerCommand(detectPackageManager(root), root)),
            };
            const digestCache = new PluginCache<typeof DigestEntry.Encoded>(`${cachePrefix}-digest.hash`);
            const home = NxWorkspace.findManifest(spec.module);
            const portable = (path: string) => Option.getOrElse(Option.liftPredicate(NxWorkspace.relativize(workspaceRoot, path), NxWorkspace.isWorkspacePath), () => path);
            const source = fileURLToPath(spec.module);
            const module = hashArray([source, ...Array.fromNullishOr(home)].map(portable));
            const hashes = decodeDigestCache(digestCache.get(module)).pipe(
                Option.filter((entry) => entry.files.every((file, index) => hashFileMemo(resolve(workspaceRoot, file)) === entry.hashes[index])),
                Option.match({
                    onSome: Struct.get('hashes'),
                    onNone: () => {
                        const { files: loaded, installed } = imports({
                            workspaceRoot,
                            files: [source, ...Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(spec.module).resolve)('#/resolve-config')), import.meta.filename],
                            follow: (path: string) => !isInstalled(realpathMemo(path)) || (home !== undefined && NxWorkspace.isContained(relative(dirname(home), path))),
                        });
                        const read = [...Array.fromNullishOr(home), ...loaded, ...installed];
                        const digests = read.map(hashFileMemo);
                        digestCache.set(module, { files: read.map(portable), hashes: digests });
                        (getDaemonClientEnvGeneration() === envGen ? [digestCache] : []).forEach((cache) => cache.writeToDisk());
                        return digests;
                    },
                }),
            );
            const digest = hashArray([pluginName, NxWorkspace.ownManifest.version ?? '', ...hashes.map((value) => value ?? '')]);
            const current = digest === loadedDigests.getOrInsertComputed(workspaceRoot, () => digest);
            const { namedInputs = {}, cli } = context.nxJsonConfiguration;
            const code = hashObject({ digest, namedInputs, manager: [cli?.packageManager ?? null, ...LOCKFILES.filter((file) => existsSync(join(workspaceRoot, file)))] });
            const slot = hashObject([dependencyKey(workspaceRoot, raw), host.cacheRoot, process.version, process.platform, process.arch, ...(process.platform === 'linux' ? [] : [operatingSystem.release()])]);
            const prior = Array.fromNullishOr(new PluginCache<StoredNodes>(cachePath).get(slot)).find((entry) => current && entry.code === code && (entry.cores === undefined || entry.cores === host.cores) && (entry.parallel === undefined || entry.parallel === host.parallel));
            const requested = new Set(files);
            const stored = prior?.groups.flatMap(({ environment, nodes }) => nodes.map((entry) => ({ ...entry, environment }))) ?? [];
            const candidates = stored.filter(({ file }) => requested.has(file));
            const definitions = hashArray(NxWorkspace.MANIFESTS.map((definition) => hashFileMemo(join(workspaceRoot, definition)) ?? ''));
            const workspaces = memory().workspaces.getOrInsertComputed(workspaceRoot, () => (prior?.workspaces.definitions === definitions ? prior.workspaces : { definitions, patterns: buildPackageJsonPatterns(workspaceRoot, (definition: string) => readJsonFile<PackageJson>(join(workspaceRoot, definition))) }));
            const matches = buildPackageJsonWorkspacesMatcher(workspaces.patterns);
            const isProject = (root: string) => {
                const folder = NxWorkspace.normalizeRoot(root);
                const manifest = posix.join(folder, 'package.json');
                return existsSync(join(workspaceRoot, folder, 'project.json')) || (matches(manifest) && existsSync(join(workspaceRoot, manifest)));
            };
            const cacheOwner = spec.cleanSharedCache === undefined ? undefined : files.toSorted().find((file) => isProject(posix.dirname(file)));
            const filesByFolder = Map.groupBy(files, posix.dirname);
            const computeStamps = Effect.fnUntraced(function* (entries: readonly CacheEntry[]) {
                return Array.zipWith(entries, yield* stampTracked(workspaceRoot, entries), ({ file, folders }, stamp) => hashArray([stamp, ...(file === cacheOwner ? [file] : []), ...folders.map((root) => `${isProject(root)}`), ...(filesByFolder.get(posix.dirname(file)) ?? [])]));
            });
            const stamps = Array.isArrayNonEmpty(candidates) ? yield* computeStamps(candidates) : [];
            const hits = new Map(candidates.flatMap((entry, i) => (entry.stamp === stamps[i] ? [[entry.file, entry] as const] : [])));
            const missed = files.filter((file) => !hits.has(file));
            const node = Array.isArrayNonEmpty(missed) ? yield* toEffect(spec.nodes(missed, makePluginContext(decodeOptions(raw ?? {}), { context, files, pluginName, targetName, isProject }, host))) : Function.constUndefined;
            const [readings, errors] = yield* Effect.partition(
                missed,
                (file) =>
                    Effect.suspend(() => toEffect(node(file))).pipe(
                        Effect.map((inference): { readonly file: string; readonly inference: NodeResult } => ({ file, inference: inference ?? {} })),
                        Effect.sandbox,
                        Effect.mapError((cause): [string, Error] => {
                            const s = Cause.squash(cause);
                            const e = Error.isError(s) ? s : new Cause.UnknownError(s);
                            return [file, e.cause === undefined ? e : new Cause.UnknownError(e, `${e.message} (cause: ${Formatter.format(e.cause)})`)];
                        }),
                    ),
                { concurrency: 'unbounded' },
            );
            const { closures } = graph;
            const executorInputs = (specifiers: readonly string[]) => {
                const loaded = specifiers.map((specifier) => closures.getOrInsertComputed(specifier, () => implementation({ workspaceRoot, specifier, isProject })));
                const ownModules = moduleGlobs(loaded.flatMap(Struct.get('folders')), loaded.flatMap(Struct.get('files')));
                return { ownModules, moduleInputs: ownModules.map((path) => posix.join('{workspaceRoot}', path)), externalDependencies: loaded.flatMap(Struct.get('packages')), installed: loaded.flatMap(Struct.get('installed')) };
            };
            const byExecutor = new Map<string, ReturnType<typeof executorInputs>>();
            const pluginSettings = Array.fromNullishOr(context.nxJsonConfiguration.extends)
                .map((base) => NxWorkspace.relativize(realpathMemo(workspaceRoot), createRequire(join(workspaceRoot, sep)).resolve(base)))
                .filter(NxWorkspace.isWorkspacePath)
                .map((path) => ({ json: NxWorkspace.fileset(path), fields: ['pluginsConfig'] }));
            const evaluated = readings.map(({ file, inference }) => {
                const own = Record.collect(inference.projects ?? {}, (root, project) => {
                    const { clean, metadata } = project;
                    const inferred = Array.isArray<ProjectDefinition['targets']>(project.targets) ? project.targets : Record.collect(project.targets ?? {}, (name, target): TargetRow => ({ name, target }));
                    const rows = inferred.flatMap((row) => {
                        const { executor } = row.target;
                        const { platforms = [], technology = spec.technology } = row;
                        const verb = row.verb ?? row.name;
                        const options: unknown = row.target.options;
                        const part = row.merge === true ? [technology, row.variant].filter(Predicate.isNotNullish).join('-') : undefined;
                        const place = (operation: string) => (row.verb === undefined ? { name: row.name } : { name: targetName(operation, part), ...(part !== undefined && { joinName: targetName(operation) }) });
                        const suite = SUITES.has(verb);
                        const launch = (suite || verb === 'bench' || row.channels !== undefined) && executor !== undefined && !executor.startsWith('nx:');
                        const settings = { ...((launch || verb === 'check') && executor === RUN && { keepGoing: true }), ...(Predicate.isObject(options) && options), ...(row.channels !== undefined && { channels: row.channels }) };
                        const base = { ...row.target, ...(Struct.keys(settings).length > 0 && { options: settings }) };
                        const annotated = { ...technologyOf(technology), ...base.metadata };
                        const policy = { module: LAUNCH, ...Struct.pick(row, ['randomSeed', 'toolchain']) };
                        const details = launch ? { ...annotated, launch: policy } : annotated;
                        const entry = { ...place(verb), suite, target: { ...base, ...(Struct.keys(details).length > 0 && { metadata: details }) }, release: row.release === true, systems: row.systems ?? [], local: row.local ?? false, platforms, limits: row.configurations ?? {}, elsewhere: isElsewhere(platforms) };
                        return launch && suite && row.randomSeed !== undefined ? [entry, { ...entry, ...place('explore'), target: { ...base, cache: false, metadata: { ...annotated, launch: { ...policy, freshSeed: true } } } }] : [entry];
                    });
                    const variants = Array.groupBy(rows, Struct.get('name'));
                    const inputDefinitions: NonNullable<ProjectConfiguration['namedInputs']> = rows.some((row) => row.joinName !== undefined || (row.suite && row.elsewhere)) ? { default: ['{projectRoot}/**/*'], ...getNamedInputs(join(workspaceRoot, root), context), ...project.namedInputs } : {};
                    const splitInputs = (inputs: NonNullable<TargetConfiguration['inputs']>) =>
                        splitInputsIntoSelfAndDependencies(
                            inputs.filter((input) => input !== '...'),
                            inputDefinitions,
                        );
                    const suiteInputs = (inputs: NonNullable<TargetConfiguration['inputs']> = ['default']) => {
                        const { selfInputs, depsInputs, projectInputs, depsFilesets } = splitInputs(inputs);
                        const defaults = selfInputs.some((entry) => 'json' in entry || ('fileset' in entry && !entry.fileset.startsWith('!'))) ? [] : splitInputs(['default']).selfInputs;
                        const selection = [...defaults, ...selfInputs].filter((entry) => !('runtime' in entry || 'externalDependencies' in entry));
                        return [...selection, '^default', ...depsInputs.map(({ input }) => `^${input}`), ...projectInputs, ...depsFilesets];
                    };
                    const operations = Record.map(variants, (group) => {
                        const [first, ...rest] = Array.match(
                            group.filter((row) => !row.elsewhere),
                            { onEmpty: () => group, onNonEmpty: Function.identity },
                        );
                        const merged = rest.reduce<TargetConfiguration>((earlier, { target }) => joinTargets(earlier, target), first.target);
                        const choices = group.flatMap(({ target, platforms, limits }) => Record.collect(target.configurations ?? {}, (name, value: unknown) => ({ name, value, platforms: limits[name] ?? platforms })));
                        const configurations = { ...Record.fromEntries(choices.map(({ name, value }) => [name, value] as const)), ...merged.configurations };
                        const target = Record.isEmptyRecord(configurations) ? merged : { ...merged, configurations };
                        const states = Array.filterMap([target.options, ...Record.values<string, unknown>(configurations)], Filter.fromPredicateOption(decodeStatedOutputs));
                        const slots = Number.ReducerMax.combineAll(states.values().map(({ outputs }) => outputs.length));
                        return {
                            target: { ...(states.length > 0 && { outputs: globalThis.Array.from({ length: slots }, (_, i) => `{options.outputs.${i}}`) }), ...(SEQUENCED_EXECUTORS.has(target.executor ?? '') ? spreadTarget(target) : target) } satisfies TargetConfiguration,
                            platforms: platformsOf(group.map(Struct.get('platforms'))),
                            selections: Record.map(Array.groupBy(choices, Struct.get('name')), (stating) => platformsOf(stating.map(Struct.get('platforms')))),
                            local: group.map(Struct.get('local')).find((local) => local === 'target') ?? group.some(({ local }) => local === true),
                            releaseElsewhere: first.elsewhere && group.some(Struct.get('release')),
                        };
                    });
                    const release = Record.values(operations).some(Struct.get('releaseElsewhere')) ? undefined : project.release;
                    const declared = Record.map(operations, ({ target }): TargetConfiguration => target);
                    const releaseRows = rows.filter(Struct.get('release'));
                    const releaseTargets = Array.dedupe(releaseRows.map(Struct.get('name')));
                    const systems = Array.dedupe(releaseRows.flatMap(Struct.get('systems')));
                    const attached = { ...technologyOf(spec.technology), ...(systems.length > 0 && { systems }) };
                    const limits = { ...(releaseTargets.length > 0 && { [targetName('attach')]: platformsOf(releaseTargets.map((name) => operations[name]?.platforms ?? [])) }), ...Record.map(operations, Struct.get('platforms')) };
                    const contributions = Array.ensure<CleanContribution>(clean ?? []);
                    const cleans = file === cacheOwner && root === posix.dirname(file) && spec.cleanSharedCache !== undefined ? [...contributions, spec.cleanSharedCache(root, host.commands().exec)] : contributions;
                    const cleaning = Array.map(Array.isReadonlyArrayNonEmpty(cleans) ? cleans : Array.of<CleanContribution>({}), ({ cwd, commands, cacheCommands, patterns, cachePatterns, ...cleaned }): TargetConfiguration => ({
                        executor: `${NxWorkspace.ownManifest.name}:clean`,
                        ...cleaned,
                        metadata: { ...technologyOf(spec.technology), ...cleaned.metadata },
                        options: { ...(commands !== undefined && { commands: addCwd(commands, cwd) }), ...(patterns !== undefined && { patterns }), ...(cacheCommands !== undefined && { cacheCommands: addCwd(cacheCommands, cwd) }), ...(cachePatterns !== undefined && { cachePatterns }) },
                        configurations: { cache: { cache: true } },
                    }));
                    const extra: Record.ReadonlyRecord<string, TargetConfiguration> = {
                        ...(releaseTargets.length > 0 && { [targetName('attach')]: { executor: `${NxWorkspace.ownManifest.name}:attach`, dependsOn: extendDependencies(releaseTargets), inputs: ['...', { dependentTasksOutputFiles: '**/*' }], configurations: { release: {} }, metadata: attached } }),
                        ...((Record.values(declared).some(({ outputs }) => outputs !== undefined && outputs.length > 0) || cleans.length > 0) && { [targetName('clean')]: { ...spreadTarget(Array.reduce(Array.tailNonEmpty(cleaning), Array.headNonEmpty(cleaning), joinTargets)), inputs: [] } }),
                    };
                    const combined = Record.union(declared, extra, mergeTargetConfigurations);
                    const resolvedRelease = release !== undefined && versionActions !== undefined && release.version?.versionActions === undefined ? { ...release, version: { versionActions, ...release.version } } : release;
                    const hasRelease = resolvedRelease !== undefined && Struct.keys(resolvedRelease).length > 0;
                    const finalizedRows = Record.map(combined, (target, name) => {
                        const parts = variants[name] ?? [];
                        const row = Option.liftPredicate(target, (candidate) => candidate.executor === RUN && candidate.metadata?.['launch'] === undefined && parts.every(({ platforms }) => platforms.length === 0)).pipe(
                            Option.flatMap(({ options, configurations = {} }) => Option.all({ options: singleCommand(options), configurations: Option.all(Record.map(configurations, (configuration: object) => (Record.isEmptyRecord({ ...configuration }) ? Option.some(configuration) : singleCommand(configuration)))) })),
                            Option.match({ onNone: () => target, onSome: ({ options, configurations }) => ({ ...target, executor: NX_RUN, options, ...(target.configurations !== undefined && { configurations }) }) }),
                        );
                        const quoted = row.executor === NX_RUN ? Struct.evolve(row, { options: quoteCommands, configurations: (values = {}) => Record.map(values, quoteCommands) }) : row;
                        const launched = quoted.metadata?.['launch'] !== undefined;
                        const specifiers = Array.dedupe([...executors(quoted), ...Record.values<string, unknown>(quoted.configurations ?? {}).flatMap((options) => executors({ options })), ...(launched ? [LAUNCH] : [])]);
                        const { ownModules, moduleInputs, externalDependencies, installed } = byExecutor.getOrInsertComputed(Formatter.formatJson(specifiers), () => executorInputs(specifiers));
                        const elsewhere = isElsewhere(limits[name] ?? []);
                        const placed = elsewhere
                            ? { ...quoted, cache: false, inputs: parts.some(Struct.get('suite')) ? suiteInputs(quoted.inputs) : [], ...(quoted.dependsOn !== undefined && { dependsOn: quoted.dependsOn.filter((entry) => (Predicate.isString(entry) ? entry.startsWith('^') : entry.dependencies === true)) }) }
                            : quoted;
                        const runs = !elsewhere && (quoted.executor ?? quoted.command) !== undefined;
                        const { inputs = ownModules.length > 0 || externalDependencies.length > 0 ? ['default', '^default'] : undefined } = placed;
                        const targetInputs = inputs === undefined || Array.isReadonlyArrayEmpty(inputs) ? inputs : joinInputs([...inputs, ...(runs ? [{ externalDependencies }] : []), ...moduleInputs, ...(launched ? pluginSettings : [])]);
                        return { target: { ...placed, ...(targetInputs !== undefined && { inputs: targetInputs }) } satisfies TargetConfiguration, ownModules, installed };
                    });
                    const finalized = Record.map(finalizedRows, Struct.get('target'));
                    const memberships = Array.groupBy(
                        Record.values(variants).flatMap((group) => Array.fromNullishOr(group.find(({ joinName }) => joinName !== undefined)?.joinName).map((joinName) => ({ name: group[0].name, joinName }))),
                        Struct.get('joinName'),
                    );
                    const joins = Record.map(memberships, (members, joinName): TargetConfiguration => {
                        const required = (finalized[joinName]?.dependsOn ?? []).filter(Predicate.isString);
                        const contributors = [...members.map(Struct.get('name')), ...required].flatMap((name) => Option.toArray(Record.get(finalized, name)));
                        const selectable = Record.fromIterableWith(Array.dedupe(contributors.flatMap(({ configurations = {} }) => Record.keys(configurations))), (configuration) => [configuration, {}] as const);
                        const technologies = Array.dedupe(contributors.flatMap((target) => target.metadata?.technologies ?? []));
                        const { selfInputs, depsInputs, projectInputs, depsFilesets, depsOutputs } = splitInputs(contributors.flatMap(({ inputs = ['default', '^default'] }) => inputs));
                        const selection = joinInputs([...selfInputs.filter((each) => ('fileset' in each ? !each.fileset.startsWith('!') : 'json' in each || 'externalDependencies' in each)), ...depsInputs, ...projectInputs, ...depsFilesets, ...depsOutputs.map((each) => ({ ...each, transitive: true }))]);
                        return {
                            executor: 'nx:noop',
                            dependsOn: extendDependencies([{ target: `${joinName}--*`, params: 'forward' }]),
                            '...': true,
                            inputs: extendDependencies(selection),
                            ...(!Record.isEmptyRecord(selectable) && { configurations: selectable }),
                            ...(technologies.length > 0 && { metadata: { technologies } }),
                        };
                    });
                    const targets = Record.map(
                        Record.union(joins, finalized, (joining, contributed) => mergeTargetConfigurations(contributed, joining)),
                        (target, name) => {
                            const holders = [name, ...(memberships[name] ?? []).map(Struct.get('name'))];
                            const platforms = platformsOf(holders.flatMap((holder) => Option.toArray(Record.get(limits, holder))));
                            const configurations = Record.filter(
                                Record.map(target.configurations ?? {}, (_, configuration) => ({ platforms: platformsOf(holders.flatMap((holder) => Option.toArray(Record.get(operations[holder]?.selections ?? {}, configuration)))) })),
                                (selected) => selected.platforms.length > 0 && !Equal.equals(selected.platforms, platforms),
                            );
                            const placement = { ...(platforms.length > 0 && { platforms }), ...(!Record.isEmptyRecord(configurations) && { configurations }), ...(operations[name]?.local && { local: operations[name].local }) };
                            return Struct.keys(placement).length === 0 ? target : { ...target, metadata: { ...target.metadata, ...placement } };
                        },
                    );
                    const { platforms = NxWorkspace.Platform.literals, ...stating } = metadata ?? {};
                    const supported = NxWorkspace.Platform.literals.filter((system) => platforms.includes(system)).toSorted();
                    const described: NonNullable<ProjectConfiguration['metadata']> = { ...technologyOf(spec.technology), ...stating, ...(supported.length < NxWorkspace.Platform.literals.length && { platforms: supported }) };
                    const rest = { ...Struct.omit(project, ['targets', 'clean', 'release', 'metadata', 'tags']), ...(Struct.keys(described).length > 0 && { metadata: described }) };
                    const tags = Array.dedupe([...(project.tags ?? []), ...(hasRelease ? ['release'] : [])]);
                    const out: Omit<ProjectConfiguration, 'root'> = { ...rest, ...(tags.length > 0 && { tags }), ...(hasRelease && { release: resolvedRelease }), ...(Struct.keys(targets).length > 0 && { targets }) };
                    const contributionsByTarget = Record.values(finalizedRows);
                    return { root, moduleFiles: Array.dedupe(contributionsByTarget.flatMap(Struct.get('ownModules'))), installed: contributionsByTarget.flatMap(Struct.get('installed')), project: out };
                });
                const configured = Record.fromEntries(own.map(({ root, project }) => [root, project] as const));
                const result: CreateNodesResult = { ...(Struct.keys(configured).length > 0 && { projects: configured }), ...(inference.externalNodes !== undefined && Struct.keys(inference.externalNodes).length > 0 && { externalNodes: { ...inference.externalNodes } }) };
                const folders = Array.dedupe([posix.dirname(file), ...own.map(Struct.get('root')), ...(inference.folders ?? [])]);
                return {
                    file,
                    result,
                    folders,
                    sources: Array.dedupe([...[file, ...Array.cartesianWith(folders, PROJECT_MANIFESTS, posix.join)].map(escapeGlob), ...(inference.sources ?? []), ...own.flatMap(Struct.get('moduleFiles'))]),
                    listings: Array.dedupe(inference.listings ?? []),
                    installed: Array.dedupe([...(inference.installed ?? []), ...own.flatMap(Struct.get('installed'))]),
                    environment: inference.environment ?? [],
                    executables: Array.dedupe(inference.executables ?? []),
                    warnings: inference.warnings ?? [],
                    edges: inference.edges ?? [],
                };
            });
            const entriesByFile = new Map<string, CacheEntry>([...hits, ...evaluated.map((entry) => [entry.file, entry] as const)]);
            const ordered = Array.flatMapNullishOr(files, (file) => entriesByFile.get(file));
            ordered.flatMap(Struct.get('warnings')).forEach((warning) => emitPluginWorkerLog('warn', warning));
            inferredEdges.set(dependencyKey(workspaceRoot, raw), ordered.flatMap(Struct.get('edges')));
            const freshStamps = current && Array.isArrayNonEmpty(evaluated) ? yield* computeStamps(evaluated) : [];
            const fresh = Array.zipWith(evaluated, freshStamps, (entry, stamp) => ({ ...entry, stamp }));
            const dirty = fresh.length > 0 || stored.length !== hits.size || prior?.workspaces.definitions !== definitions;
            const groups = () => Record.values(Array.groupBy([...hits.values(), ...fresh], ({ environment }) => hashObject(environment))).map((group) => ({ environment: group[0].environment, nodes: group.map(Struct.omit(['environment'])) }));
            const trackedHost = { ...((host.read.has('cores') || (hits.size > 0 && prior?.cores !== undefined)) && { cores: host.cores }), ...((host.read.has('parallel') || (hits.size > 0 && prior?.parallel !== undefined)) && { parallel: host.parallel }) };
            const write = Effect.suspend(() =>
                publishCache<StoredNodes>(cachePath, envGen, (entries) => ({
                    ...Record.filter(entries, (entry, key) => key !== slot && (entry.workspaceRoot === workspaceRoot ? entry.code === code : entry.workspaceRoot !== undefined && existsSync(entry.workspaceRoot))),
                    [slot]: { workspaceRoot, code, ...trackedHost, workspaces, groups: groups() },
                })),
            );
            yield* current && dirty ? write : Effect.void;
            yield* publishInstalled(workspaceRoot, envGen);
            const results: CreateNodesResultArray = ordered.map(({ file, result }) => [file, result]);
            return Array.isReadonlyArrayNonEmpty(errors) ? yield* Effect.die(new AggregateCreateNodesError(errors, results)) : results;
        });

        const preTasksExecution = UndefinedOr.map(spec.hooks?.preTasksExecution, (fn) => hook<Parameters<PreTasksExecution>[1]>(fn));
        const postTasksExecution = UndefinedOr.map(spec.hooks?.postTasksExecution, (fn) => hook<Parameters<PostTasksExecution>[1]>(fn));

        const createNodes: CreateNodes<Encoded & TargetNames> = [
            spec.glob,
            (files, raw, context) => {
                inferredEdges.delete(dependencyKey(context.workspaceRoot, raw));
                return Array.match(isPluginEnabled(pluginName) ? files : [], {
                    onEmpty: () => Promise.resolve(Array.empty<readonly [string, CreateNodesResult]>()),
                    onNonEmpty: (matched) => {
                        const graph = graphs.getOrInsertComputed(context.nxJsonConfiguration, () => new Map()).getOrInsertComputed(context.workspaceRoot, () => createGraphMemory(context.workspaceRoot));
                        return activeGraph.run(graph, () => Effect.runPromise(runNodes(matched, raw, context)));
                    },
                });
            },
        ];

        return { name: pluginName, createNodes, ...(createDependencies !== undefined && { createDependencies }), ...(preTasksExecution !== undefined && { preTasksExecution }), ...(postTasksExecution !== undefined && { postTasksExecution }) };
    },
    {
        installedPath,
        locate: (directories: readonly string[], program: string, accepts: (file: ReturnType<typeof installedPath>) => boolean = Struct.get('executable')) => {
            const paths = directories.map((dir) => join(dir, program));
            const winner = paths.values().map(installedPath).find(accepts);
            return { executables: winner === undefined ? paths : paths.slice(0, paths.indexOf(winner.path) + 1), selected: Array.fromNullishOr(winner) };
        },
        external: (type: string, identity: object): ProjectGraphExternalNode => {
            const hash = hashObject(identity);
            const name = `${type}:${hash}`;
            return { type, name, data: { packageName: name, version: hash, hash } };
        },
        installedFileHash: (path: string) => hashInstalled(path),
        imports: (input: Parameters<typeof imports>[0]) => {
            const { folders, ...read } = imports(input);
            return { ...read, files: [...read.files, ...folders.map((folder) => join(folder, '**/*'))] };
        },
        answers: answerFiles,
        executors,
        implementation,
        configInputs,
        joinInputs,
        hasConfig,
        configFile: (tool: string, folder = '**') => posix.join(folder, `${tool}.config.{${CONFIG_EXTENSIONS.join(',')}}`),
        extendedConfigs,
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
        help: (command: string, ...args: readonly string[]) => ({ command, example: Array.match(args, { onEmpty: () => ({}), onNonEmpty: (values) => ({ args: [...values] }) }) }),
        config: Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(
            spec: Pick<Parameters<typeof evaluate<S>>[0], 'module' | 'reply' | 'task'> &
                Pick<Parameters<typeof imports>[0], 'specifiers'> &
                Pick<Parameters<typeof configInputs>[0], 'folders' | 'codegen'> & {
                    readonly context: Pick<PluginContext<unknown>, 'workspaceRoot' | 'namedInput'>;
                    readonly file: string;
                    readonly typescript?: (evaluated: Effect.Success<ReturnType<typeof evaluate<S>>>) => Pick<Parameters<typeof configInputs>[0], 'folders' | 'tsconfigs'>;
                },
        ) {
            const { context, file, module, reply, specifiers = [], task = { file } } = spec;
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            const { workspaceRoot } = context;
            const evaluated = yield* evaluate({ module, reply, task, source: { workspaceRoot, file } });
            const deps = imports({ workspaceRoot, file, files: evaluated.loaded, specifiers });
            const inputs = configInputs({ workspaceRoot, root, input: context.namedInput(root), loaded: evaluated.loaded, packages: deps.packages, ...Struct.pick(spec, ['folders', 'codegen']), ...spec.typescript?.(evaluated) });
            return { root, evaluated, ...deps, ...inputs, installed: Array.union(deps.installed, inputs.installed), sources: Array.dedupe([...evaluated.loaded, ...inputs.tsconfigs].map(escapeGlob)) };
        }),
        bench: (
            context: Pick<PluginContext<unknown>, 'executor'>,
            spec: TargetDescription & Pick<TargetConfiguration, 'executor' | 'dependsOn' | 'inputs' | 'outputs' | 'configurations' | 'defaultConfiguration' | 'weight'> & Pick<TargetRow, 'toolchain'> & { readonly options?: Record.ReadonlyRecord<string, unknown> },
        ): TargetRow => {
            const target: TargetConfiguration = { ...Struct.pick(spec, ['dependsOn', 'inputs', 'outputs', 'configurations', 'defaultConfiguration', 'weight']), executor: spec.executor ?? context.executor('bench'), parallelism: false, options: spec.options ?? {}, metadata: describe(spec) };
            return { verb: 'bench', ...Struct.pick(spec, ['technology', 'toolchain']), target };
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Plugin };
