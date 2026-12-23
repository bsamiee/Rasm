import { AsyncLocalStorage } from 'node:async_hooks';
import { execFileSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { createRequire, isBuiltin } from 'node:module';
import { availableParallelism } from 'node:os';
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
    type TargetConfiguration,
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
    mergeTargetConfigurations,
    type PackageJson,
    parseExecutor,
    PluginCache,
    quoteShellArg,
} from '@nx/devkit/internal';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import { Array, Cause, Effect, Filter, Formatter, Function, Match, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { splitInputsIntoSelfAndDependencies } from 'nx/src/hasher/task-hasher';
import { findImports } from 'nx/src/native';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import { evaluate } from '#/evaluate';
import type { clean } from '#/executors/clean/executor';
import type { releasePublish } from '#/executors/release-publish/executor';
import type { upgrade } from '#/executors/upgrade/executor';
import { Generator } from '#/generator';
import type { Launch } from '#/launch';
import type { MSBuild } from '#/msbuild';
import { Reach } from '#/reach';
import type { Runtime } from '#/runtime';
import { NxWorkspace, WorkspaceDependencies } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const activeGraph = new AsyncLocalStorage<ReturnType<typeof createGraphMemory>>();
const CLEAN_TARGET_FIELDS = ['configurations', 'dependsOn', 'parallelism', 'metadata'] as const;
const DECLARATION_FILE = /\.d\.[cm]?ts$/v;
const FLAKE = ['flake.nix', 'flake.lock'] as const;
const graphs = new WeakMap<CreateNodesContext['nxJsonConfiguration'], Map<string, ReturnType<typeof createGraphMemory>>>();
const NX_RUN = 'nx:run-commands';
const PLATFORM_INPUT = { runtime: 'node -p process.platform+process.arch' } as const;
const PROJECT_MANIFESTS = ['project.json', 'package.json'] as const;
const RELEASE_PUBLISH = 'nx-release-publish';
const RUN = `${NxWorkspace.library.name}:run`;
const SEQUENCED_EXECUTORS = new Set(['clean', 'upgrade'].map((n) => `${NxWorkspace.library.name}:${n}`));
const SPREAD_OPTION_KEYS = new Set(['commands', 'patterns', 'cacheCommands', 'cachePatterns']);
const SUITES = new Set(['test', 'test-host']);
const TS_SOURCE = /\.[cm]?tsx?$/v;
const TYPE_ONLY_IMPORT = /^[\s--[\n\r\u{2028}\u{2029}]]*(?:export|import)\s+(?:type\s+(?:\{[^\}]*\}|\*(?:\s+as\s+[\p{ID_Continue}$]+)?|[\p{ID_Continue}$]+)|\{\s*type\s[^,\}]+(?:,\s*type\s[^,\}]+)*(?:,\s*)?\})\s*from\s*["'][^"']+["']\s*;?/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

type TargetNames = Readonly<Partial<Record<`${string}TargetName`, string>>>;
type MaybeAsync<A> = A | Promise<A> | Effect.Effect<A, Error | readonly Error[], Runtime['Services']>;
type CleanContribution = Omit<(typeof clean)['options']['Encoded'], 'cache' | 'dryRun'> & { readonly [Field in (typeof CLEAN_TARGET_FIELDS)[number]]?: TargetConfiguration[Field] };
type TargetRow = ({ readonly name: string; readonly verb?: never } | { readonly name?: never; readonly verb: string }) & {
    readonly target: TargetConfiguration;
    readonly release?: boolean;
    readonly platforms?: readonly (typeof NxWorkspace.Platform.Type)[];
    readonly technology?: string | null;
    readonly variant?: string;
    readonly merge?: boolean;
    readonly channels?: readonly (typeof Launch.Channel.Type)[];
    readonly modules?: readonly string[];
    readonly sampling?: typeof Launch.Sampling.Type;
    readonly toolchain?: typeof Launch.Toolchain.Type;
};
type Described = Pick<TargetRow, 'technology'> & { readonly description?: string; readonly help?: string };
type ProjectDefinition = Omit<ProjectConfiguration, 'root' | 'targets' | 'metadata'> & { readonly metadata?: ProjectConfiguration['metadata'] & Pick<TargetRow, 'channels'>; readonly targets?: Record.ReadonlyRecord<string, TargetConfiguration> | readonly TargetRow[]; readonly clean?: CleanContribution };
type StampTrackers = { readonly sources: readonly string[]; readonly listings: readonly string[]; readonly installed: readonly string[]; readonly environment: readonly (string | { readonly ignoreCase: string })[]; readonly executables?: readonly string[] };
type Reader = { readonly root: string; readonly target: string; readonly modules: readonly string[] };
type Generators = { readonly sources: readonly string[]; readonly projects: readonly (readonly string[])[] };
type NodeResult = Partial<StampTrackers> & { readonly projects?: Record.ReadonlyRecord<string, ProjectDefinition>; readonly externalNodes?: Record.ReadonlyRecord<string, ProjectGraphExternalNode>; readonly edges?: readonly RawProjectGraphDependency[]; readonly warnings?: readonly string[] };
type PluginContext<Options> = ReturnType<typeof makePluginContext> & { readonly options: Options };
type PackageClosure = { readonly workspace: readonly { readonly name: string; readonly root: string }[]; readonly packages: readonly string[]; readonly installed: readonly string[] };
type ImportResult = PackageClosure & { readonly files: readonly string[]; readonly edges: readonly (readonly [from: string, to: string])[]; readonly dynamic: readonly (PackageClosure & { readonly name: string })[] };
type Plugin<Options = unknown> = { readonly Context: PluginContext<Options>; readonly CleanContribution: CleanContribution; readonly ProjectDefinition: ProjectDefinition; readonly TargetRow: TargetRow; readonly NodeResult: NodeResult };

const Limits = Schema.Struct({ os: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), ...WorkspaceDependencies.fields });
const ProjectName = Schema.Struct({ name: Schema.NonEmptyString });
const PackageName = Schema.Union([Schema.Struct({ nx: ProjectName }), ProjectName]);
const DeclaredTargets = Schema.Struct({ targets: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const PackageTargets = Schema.Struct({ nx: DeclaredTargets.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ targets: {} }))) });
const Words = Schema.NonEmptyArray(Schema.String.check(Schema.isPattern(/^(?!.*\{args)/sv)));
const Surroundings = Schema.Struct({ cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)) });
const DigestEntry = Schema.Struct({ files: Schema.Array(Schema.String), hashes: Schema.String.pipe(Schema.NullOr, Schema.Array), manifest: Schema.optionalKey(Schema.String), manifestHash: Schema.String, code: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

const decodeTargetOverrides = Schema.decodeUnknownSync(Schema.Record(Schema.String, Schema.NonEmptyString));
const decodeDigestCache = Schema.decodeUnknownOption(DigestEntry);
const decodeStatedOutputs = Schema.decodeUnknownOption(Schema.Struct({ outputs: Schema.Array(Schema.Unknown) }));
const decodeSingleCommand = Schema.decodeUnknownOption(Schema.Struct({ ...Surroundings.fields, commands: Schema.Tuple([Schema.Union([Schema.Struct({ ...Surroundings.fields, command: Words }), Words])]), keepGoing: Schema.optionalKey(Schema.Boolean) }), { onExcessProperty: 'error' });
const decodePolicy = Schema.decodeUnknownOption(Schema.Struct({ module: Schema.NonEmptyString }));
const decodePlatforms = Schema.decodeUnknownOption(Schema.Array(Schema.Unknown));
const isPlatform = Schema.is(NxWorkspace.Platform);

// --- [GRAPH_MEMORY]

const createGraphMemory = (evaluations: Parameters<typeof MSBuild.evaluate>[0]['evaluations'] = new Map()) => ({
    cores: availableParallelism(),
    evaluations,
    hashes: new Map<string, string | null>(),
    realpaths: new Map<string, string>(),
    listings: new Map<string, Promise<readonly string[]>>(),
    installed: new Map<string, string>(),
    exec: new Map<string, string>(),
    bins: new Map<string, string | null>(),
    workspaceMatcher: new Map<string, (file: string) => boolean>(),
    owners: new Map<string, string>(),
    links: new Map<string, readonly string[]>(),
    closures: new Map<string, ReturnType<typeof implementation>>(),
    flakes: new Map<string, readonly string[]>(),
    imports: { scans: new Map<string, { readonly static: readonly string[]; readonly dynamic: readonly string[] }>(), targets: new Map<string, Map<string, Result.Result<string, string | undefined>>>(), manifests: new Map<string, Map<string, string | undefined>>(), walks: new Map<string, ImportResult>() },
});

const memory = () => activeGraph.getStore() ?? createGraphMemory();
const hashFileMemo = (at: string): string | null => memory().hashes.getOrInsertComputed(at, () => hashFile(at));
const realpathMemo = (at: string): string => memory().realpaths.getOrInsertComputed(at, () => UndefinedOr.liftThrowable((f: string) => realpathSync(f))(at) ?? at);

const computeStamps = Effect.fnUntraced(function* (workspaceRoot: string, entries: readonly StampTrackers[]) {
    const mem = memory();
    const sources = Array.match(entries, {
        onEmpty: () => Effect.succeed(Array.empty<string>()),
        onNonEmpty: (matched) =>
            Effect.promise(() =>
                hashMultiGlobWithWorkspaceContext(
                    workspaceRoot,
                    matched.map((entry) => [...entry.sources]),
                ),
            ),
    });
    const listings = Effect.forEach(entries, ({ listings: l }) => Effect.forEach(l, (p) => Effect.promise(() => mem.listings.getOrInsertComputed(p, () => globWithWorkspaceContext(workspaceRoot, [p]))), { concurrency: 'unbounded' }), { concurrency: 'unbounded' });
    const [sourceHashes, listed, whichMod] = yield* Effect.all([sources, listings, entries.some((e) => (e.executables?.length ?? 0) > 0) ? Effect.promise(() => import('which')) : Effect.undefined], { concurrency: 'unbounded' });
    const env = Array.sortWith(Record.toEntries(Record.filter(process.env, Predicate.isString)), ([name]) => name, Order.String);
    const names = Map.groupBy(env, ([name]) => name.toUpperCase());
    return entries.map(({ installed, environment, executables = [] }, i) => {
        const installedHash = mem.installed.getOrInsertComputed(hashArray([...installed]), () => hashObject(installed.map((at) => [at, realpathMemo(at), hashFileMemo(at)])));
        const envPairs = environment.flatMap((entry): readonly (readonly [string, string | null])[] =>
            Match.value(entry).pipe(
                Match.when(Predicate.isString, (name) => (name.endsWith('*') ? env.filter(([key]) => key.startsWith(name.slice(0, -1))) : [[name, process.env[name] ?? null] as const])),
                Match.orElse(({ ignoreCase }) => names.get(ignoreCase.toUpperCase()) ?? []),
            ),
        );
        const bins =
            executables.length > 0 && whichMod !== undefined ? [hashObject(executables.map((c) => [c, Option.match(Option.fromNullishOr(mem.bins.getOrInsertComputed(c, () => whichMod.default.sync(c, { nothrow: true }))), { onNone: Function.constNull, onSome: (f) => [f, hashFileMemo(f)] as const })] as const))] : [];
        return hashArray([sourceHashes[i] ?? '', hashArray((listed[i] ?? []).flat().toSorted()), installedHash, hashObject(envPairs), ...bins]);
    });
});

// --- [TARGETS]

const extendDependencies = <A>(items: readonly A[]): (A | '...')[] => (items[0] === '...' ? [...items] : ['...', ...items]);
const describe = ({ description, help }: Described, example = {}): NonNullable<TargetConfiguration['metadata']> => ({ ...(description !== undefined && { description }), ...(help !== undefined && { help: { command: help, example } }) });
const resolveTargetName = (options: unknown, verb: string, part?: string): string => {
    const custom = Predicate.isObject(options) ? options[`${String.camelCase(verb)}TargetName`] : undefined;
    const name = Predicate.isString(custom) && String.isNonEmpty(custom) ? custom : verb;
    return part === undefined ? name : `${name}--${part}`;
};
const quoteCommand = (cmd: unknown): unknown => {
    const w = Array.isArray(cmd) && cmd.every(Predicate.isString) ? cmd.map(quoteShellArg).join(' ') : cmd;
    return Predicate.hasProperty(w, 'command') ? Struct.evolve(w, { command: quoteCommand }) : w;
};
const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });
const singleCommand = (options: unknown) =>
    Option.map(decodeSingleCommand(options), ({ commands: [entry], keepGoing: _, ...shared }) => {
        const { env, ...stated } = 'command' in entry ? entry : { command: entry };
        return { ...shared, ...stated, ...((shared.env ?? env) !== undefined && { env: { ...shared.env, ...env } }) };
    });
const joinInputs = (inputs: NonNullable<TargetConfiguration['inputs']>): NonNullable<TargetConfiguration['inputs']> => {
    const [external, kept] = Array.partition(inputs, (e) => (Predicate.hasProperty(e, 'externalDependencies') && Array.isArray(e.externalDependencies) ? Result.succeed(e.externalDependencies) : Result.fail(e)));
    return [...Array.dedupe(kept), ...(external.length > 0 ? [{ externalDependencies: Array.dedupe(external.flat()) }] : [])];
};

const spreadTarget = (target: TargetConfiguration, allArrays = false): TargetConfiguration => {
    const stated: unknown = target.options;
    const scoped = SEQUENCED_EXECUTORS.has(target.executor ?? '') && Predicate.isObject(stated) && (Array.isArray(stated['commands']) || Array.isArray(stated['cacheCommands']));
    const cwd = scoped && Predicate.isString(stated['cwd']) ? stated['cwd'] : undefined;
    const shared = scoped && Predicate.isObject(stated['env']) ? stated['env'] : undefined;
    const spreadRecord = (record: Record.ReadonlyRecord<string, unknown>, scopeCommands: boolean) =>
        Record.filterMap(record, (v, k) => {
            const shouldSpread = (allArrays || SPREAD_OPTION_KEYS.has(k)) && Array.isArray(v);
            const entries =
                shouldSpread && scopeCommands && (k === 'commands' || k === 'cacheCommands') && (cwd !== undefined || shared !== undefined)
                    ? v.map((e: unknown) => {
                          const cmd = Array.isArray(e) ? { command: e } : e;
                          const ownCwd = Predicate.hasProperty(cmd, 'cwd') && Predicate.isString(cmd.cwd) ? cmd.cwd : cwd;
                          const ownEnv = Predicate.hasProperty(cmd, 'env') && Predicate.isObject(cmd.env) ? { ...shared, ...cmd.env } : shared;
                          return e === '...' || !Predicate.isObject(cmd) || 'executor' in cmd ? e : { ...cmd, ...(ownCwd !== undefined && { cwd: ownCwd }), ...(ownEnv !== undefined && { env: ownEnv }) };
                      })
                    : v;
            return scopeCommands && ((k === 'cwd' && cwd !== undefined) || (k === 'env' && shared !== undefined)) ? Result.failVoid : Result.succeed(shouldSpread && Array.isArray(entries) ? extendDependencies(entries) : v);
        });
    return {
        ...target,
        ...(target.dependsOn !== undefined && { dependsOn: extendDependencies(target.dependsOn) }),
        ...(target.inputs !== undefined && { inputs: extendDependencies(target.inputs) }),
        ...(target.outputs !== undefined && { outputs: extendDependencies(target.outputs) }),
        ...(allArrays && target.syncGenerators !== undefined && { syncGenerators: extendDependencies(target.syncGenerators) }),
        ...(Predicate.isObject(stated) && { options: spreadRecord(stated, true) }),
        ...(allArrays && target.configurations !== undefined && { configurations: Record.map(target.configurations, (c: unknown) => (Predicate.isObject(c) ? spreadRecord(c, false) : c)) }),
    };
};

// --- [INPUTS]

const hasConfig = (folder: string, tool: string): boolean => ['ts', 'mts', 'cts', 'js', 'mjs', 'cjs'].some((ext) => existsSync(join(folder, `${tool}.config.${ext}`)));
const configInputs = (spec: { readonly workspaceRoot: string; readonly root: string; readonly input: string; readonly loaded: readonly string[]; readonly packages: readonly string[]; readonly folders?: readonly string[]; readonly codegen?: string; readonly jsonCache?: RawTsconfigJsonCache }) => {
    const { workspaceRoot, root, input, loaded, packages, folders = [root], codegen, jsonCache = new Map() } = spec;
    const probes = folders.filter(NxWorkspace.isWorkspacePath).map((f) =>
        Array.span(
            NxWorkspace.ancestorsOrSelf(f).map((at) => posix.join(at, 'tsconfig.json')),
            (at) => !existsSync(join(workspaceRoot, at)),
        ),
    );
    const load: (id: '@nx/js/internal') => { readonly walkTsconfigExtendsChain: typeof walkTsconfigExtendsChain } = createRequire(import.meta.url);
    const chain = new Set<string>();
    probes
        .flatMap(([, present]) => Array.take(present, 1))
        .forEach((at) => {
            load('@nx/js/internal').walkTsconfigExtendsChain(
                join(workspaceRoot, at),
                (file) => {
                    chain.add(NxWorkspace.relativize(workspaceRoot, file));
                    return 'continue';
                },
                { jsonCache },
            );
        });
    const extended = [...chain];
    const outside = (at: string) => NxWorkspace.isWorkspacePath(at) && posix.dirname(at) !== root;
    const tsJson = Array.difference(extended, Array.fromNullishOr(['tsconfig.base.json', 'tsconfig.json'].find((f) => existsSync(join(workspaceRoot, f)))))
        .filter(outside)
        .map((at) => ({ json: NxWorkspace.fileset(at), fields: ['compilerOptions'], excludeFields: ['compilerOptions.plugins'] }));
    const inputs = [`^${input}`, ...loaded.filter(outside).map((at) => NxWorkspace.fileset(at)), ...tsJson, ...(codegen === undefined ? [] : [{ dependentTasksOutputFiles: '**/!(*.tsbuildinfo)', transitive: true }]), { externalDependencies: [...packages] }];
    return { dependsOn: Array.fromNullishOr(codegen), inputs, tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(NxWorkspace.isWorkspacePath) };
};

const scanImports = (paths: readonly string[]) => {
    const { scans } = memory().imports;
    const uncached = paths.filter((at) => !DECLARATION_FILE.test(at) && !scans.has(at));
    const grouped = Array.isReadonlyArrayNonEmpty(uncached) ? Array.groupBy(findImports({ [NxWorkspace.library.name]: uncached }), Struct.get('file')) : {};
    return paths.map(
        (at) =>
            [
                at,
                scans.getOrInsertComputed(at, () => {
                    const rows = grouped[at] ?? [];
                    const rawStatic = rows.flatMap(Struct.get('staticImportExpressions')).filter((s) => !DECLARATION_FILE.test(s));
                    const runtime = TS_SOURCE.test(at) && rawStatic.length > 0 ? (UndefinedOr.liftThrowable((p: string) => readFileSync(p, 'utf-8'))(at)?.replaceAll(TYPE_ONLY_IMPORT, '') ?? '') : undefined;
                    return { static: runtime === undefined ? rawStatic : rawStatic.filter((s) => [`'${s}'`, `"${s}"`].some((quoted) => runtime.includes(quoted))), dynamic: rows.flatMap(Struct.get('dynamicImportExpressions')).filter((s) => !DECLARATION_FILE.test(s)) };
                }),
            ] as const,
    );
};

const manifestFor = (specifier: string, from: string) =>
    memory()
        .imports.manifests.getOrInsertComputed(from, () => new Map())
        .getOrInsertComputed(specifier, () => NxWorkspace.findManifest(specifier, from));

const resolveImports = (from: string, follows: (at: string) => boolean) => {
    const { targets } = memory().imports;
    const [resolved, missing] = Array.partition(
        scanImports([from]).flatMap(([, found]) =>
            [...found.static, ...found.dynamic]
                .filter((s) => !isBuiltin(s) && (/^(?:[#.\/]|file:)/v.test(s) || Option.exists(Option.fromUndefinedOr(manifestFor(s, from)), (m) => follows(m) || follows(realpathMemo(m)))))
                .map((s) => targets.getOrInsertComputed(from, () => new Map()).getOrInsertComputed(s, () => Result.try({ try: () => createRequire(from).resolve(s), catch: () => manifestFor(/^[#.]/v.test(s) ? pathToFileURL(from).href : s, from) }))),
        ),
        Function.identity,
    );
    return { modules: resolved.filter((r) => isAbsolute(r) && !DECLARATION_FILE.test(r) && follows(r)), missing: missing.filter(Predicate.isNotUndefined).map(realpathMemo).filter(follows) };
};

const imports = (input: { readonly workspaceRoot: string; readonly file?: string; readonly files?: readonly string[]; readonly specifiers?: readonly string[]; readonly follow?: boolean | ((at: string) => boolean); readonly generated?: { readonly root: string; readonly names: readonly string[] } }): ImportResult => {
    const walk = () => {
        const { workspaceRoot, file, files = [], specifiers = [], follow = false, generated } = input;
        const entryFiles = Array.dedupe([...Array.fromNullishOr(file), ...files].map((at) => (isAbsolute(at) ? at : join(workspaceRoot, at))));
        const realRoot = realpathMemo(workspaceRoot);
        const follows = Predicate.isFunction(follow) ? follow : (at: string) => NxWorkspace.isWorkspacePath(NxWorkspace.relativize(workspaceRoot, at)) || NxWorkspace.isWorkspacePath(NxWorkspace.relativize(realRoot, realpathMemo(at)));
        const scannedFiles = follow === false ? entryFiles : Reach.from(entryFiles, (at) => resolveImports(at, follows).modules);
        const edges = follow === false ? [] : scannedFiles.flatMap((from) => resolveImports(from, follows).modules.map((to) => [from, to] as const));
        const fallbackDirs = follow === false ? [] : scannedFiles.flatMap((at) => resolveImports(at, follows).missing.map((manifest) => join(dirname(manifest), '**/*')));
        const resolvePkgs = (found: readonly (readonly [string, string])[]): PackageClosure => {
            const manifests = Reach.from(
                found.filter(([s]) => !isBuiltin(s) && !/^[#.]/v.test(s)).flatMap(([s, from]) => Array.fromNullishOr(manifestFor(s, from))),
                (at) => {
                    const real = realpathMemo(at);
                    const { dependencies, optionalDependencies } = follow === false && NxWorkspace.isWorkspacePath(NxWorkspace.relativize(realRoot, real)) ? readJsonFile<PackageJson>(real) : {};
                    return Record.keys({ ...dependencies, ...optionalDependencies }).flatMap((name) => Array.fromNullishOr(manifestFor(name, real)));
                },
            );
            const [workspace, packages] = Array.partition(Array.dedupe(manifests.map(realpathMemo)), (real) => {
                const rel = NxWorkspace.relativize(realRoot, real);
                const { name } = readJsonFile<PackageJson>(real);
                return NxWorkspace.isWorkspacePath(rel) ? Result.succeed({ name, root: posix.dirname(rel) }) : Result.fail(real.split(sep).includes('node_modules') ? name : undefined);
            });
            return { workspace, packages: Array.dedupe(packages.filter(Predicate.isString)), installed: Array.dedupe(manifests.filter((at) => at.split(sep).includes('node_modules'))) };
        };
        const scanned = scanImports(scannedFiles);
        const allow = ([s, from]: readonly [string, string]) => generated === undefined || !NxWorkspace.isContained(relative(generated.root, from)) || !generated.names.some((n) => s === n || s.startsWith(`${n}/`));
        const seedFrom = UndefinedOr.match(file, { onUndefined: () => entryFiles[0] ?? join(workspaceRoot, 'package.json'), onDefined: (f) => (isAbsolute(f) ? f : join(workspaceRoot, f)) });
        const staticEdges = [...specifiers.map((s) => [s, seedFrom] as const), ...scanned.flatMap(([from, f]) => f.static.map((s) => [s, from] as const))].filter(allow);
        const dynamicEdges = scanned.flatMap(([from, f]) => f.dynamic.map((s) => [s, from] as const)).filter(allow);
        const dynamic = dynamicEdges.flatMap(([s, from]) => {
            const closure = resolvePkgs([[s, from]]);
            return Array.take(closure.workspace, 1).map(({ name }) => ({ name, ...closure }));
        });
        return { files: Array.dedupe([...scannedFiles, ...fallbackDirs]), edges, ...resolvePkgs(follow === false ? staticEdges : [...staticEdges, ...dynamicEdges]), dynamic };
    };
    return Predicate.isFunction(input.follow) ? walk() : memory().imports.walks.getOrInsertComputed(hashObject(input), walk);
};

const executors = ({ executor, options }: { readonly executor?: unknown; readonly options?: unknown }): readonly string[] => [
    ...(Predicate.isString(executor) && !executor.startsWith('nx:') ? [executor] : []),
    ...(Predicate.hasProperty(options, 'commands') && Array.isArray(options.commands) ? options.commands.filter(Predicate.isObject).flatMap(executors) : []),
    ...(Predicate.hasProperty(options, 'generators') && Array.isArray(options.generators) ? options.generators.flatMap((held) => (Predicate.hasProperty(held, 'module') && Predicate.isString(held.module) ? [held.module] : [])) : []),
];

const implementation = ({ workspaceRoot, specifier, isProject }: { readonly workspaceRoot: string; readonly specifier: string; readonly isProject: (root: string) => boolean }): { readonly folders: readonly string[]; readonly files: readonly string[]; readonly packages: readonly string[] } => {
    const [provider, name] = specifier.includes(':') ? parseExecutor(specifier) : [specifier, undefined];
    const manifest = UndefinedOr.map(NxWorkspace.findManifest(provider, join(workspaceRoot, 'package.json')), realpathMemo);
    const stated = UndefinedOr.map(manifest, (at) => readJsonFile<PackageJson>(at));
    const home = manifest !== undefined && Predicate.and(NxWorkspace.isWorkspacePath, isProject)(NxWorkspace.relativize(realpathMemo(workspaceRoot), dirname(manifest))) ? manifest : undefined;
    const listed = home !== undefined && name !== undefined && stated?.executors !== undefined ? join(dirname(home), stated.executors) : undefined;
    const definition = listed === undefined || name === undefined ? undefined : readJsonFile<ExecutorsJson>(listed).executors?.[name];
    const folders = listed !== undefined && definition !== undefined && !Predicate.isString(definition) ? [dirname(join(dirname(listed), definition.schema))] : [];
    const entries = home !== undefined && name === undefined ? [createRequire(join(workspaceRoot, 'package.json')).resolve(specifier)] : folders.flatMap((at) => readdirSync(at, { recursive: true, withFileTypes: true }).flatMap((entry) => (entry.isFile() ? [join(entry.parentPath, entry.name)] : [])));
    const installed = home === undefined && manifest?.split(sep).includes('node_modules') === true && String.isNonEmpty(stated?.version ?? '') ? [stated?.name ?? provider] : [];
    const { files, packages } = entries.length === 0 ? { files: [], packages: installed } : imports({ workspaceRoot, files: entries, follow: true });
    return { folders: folders.map((at) => NxWorkspace.relativize(workspaceRoot, at)), files: files.map((file) => NxWorkspace.relativize(workspaceRoot, file)), packages };
};

// --- [PLUGIN]

const isPluginDisabled = (name: string): boolean =>
    Option.exists(Option.fromUndefinedOr(process.env['NX_DISABLE_PLUGINS']), (raw) =>
        raw
            .split(',')
            .map(String.trim)
            .filter(String.isNonEmpty)
            .some((d) => d === name || d === NxWorkspace.slug(name) || d === name.replace(/^(?:@[^\/]+\/)?nx-/v, '')),
    );

const toEffect = <A>(v: MaybeAsync<A>): Effect.Effect<A, Error> => (Effect.isEffect(v) ? Effect.promise(() => import('#/runtime')).pipe(Effect.flatMap(({ Runtime }) => Runtime.provide(v))) : Effect.promise(() => Promise.resolve(v)));

const makePluginContext = ({ context, files, pluginName, raw, isProject }: { readonly context: CreateNodesContext; readonly files: readonly string[]; readonly pluginName: string; readonly raw: unknown; readonly isProject: (root: string) => boolean }) => {
    const { workspaceRoot } = context;
    const declaredNames = new Map<string, Option.Option<string>>();
    const readJson = <A>(file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.liftThrowable(readJsonFile)(isAbsolute(file) ? file : join(workspaceRoot, file)).pipe(Option.flatMap(Schema.decodeUnknownOption(schema)));
    const readProjectName = (root: string, fallback?: string): string =>
        Option.getOrElse(
            declaredNames.getOrInsertComputed(NxWorkspace.normalizeRoot(root), (dir) =>
                readJson(posix.join(dir, 'project.json'), ProjectName).pipe(
                    Option.map(Struct.get('name')),
                    Option.orElse(() => Option.map(readJson(posix.join(dir, 'package.json'), PackageName), (d) => ('nx' in d ? d.nx.name : d.name))),
                ),
            ),
            () => fallback ?? (NxWorkspace.normalizeRoot(root) === '.' ? basename(workspaceRoot) : posix.basename(NxWorkspace.normalizeRoot(root))),
        );
    const readDeclaredTargets = (root: string): Record.ReadonlyRecord<string, unknown> => ({
        ...Option.match(readJson(posix.join(NxWorkspace.normalizeRoot(root), 'package.json'), PackageTargets), { onNone: Record.empty, onSome: ({ nx }) => nx.targets }),
        ...Option.match(readJson(posix.join(NxWorkspace.normalizeRoot(root), 'project.json'), DeclaredTargets), { onNone: Record.empty, onSome: Struct.get('targets') }),
    });
    const inputOf = (root: string): 'production' | 'default' => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default');
    const resolveOutput = (template: string, root: string, projectName?: string) => NxWorkspace.normalizeRoot(interpolate(normalizePath(template).replace(/^\/+/v, ''), { workspaceRoot: '.', projectRoot: NxWorkspace.normalizeRoot(root), projectName: projectName ?? readProjectName(root) })).replace(/^\/+/v, '');
    const codegen = resolveTargetName(raw, 'codegen');
    const realRoot = realpathMemo(workspaceRoot);
    const rootOf = (manifest: string) => posix.dirname(NxWorkspace.relativize(realRoot, manifest));
    const ownerOf = (at: string) => memory().owners.getOrInsertComputed(dirname(at), () => realpathMemo(NxWorkspace.findManifest(pathToFileURL(at).href) ?? join(workspaceRoot, 'package.json')));
    const linked = (manifest: string) =>
        memory().links.getOrInsertComputed(manifest, () =>
            Option.match(readJson(manifest, WorkspaceDependencies), { onNone: Array.empty<string>, onSome: (held) => WorkspaceDependencies.names(held) })
                .map((name) => {
                    const own = join(dirname(manifest), 'node_modules', name, 'package.json');
                    return realpathMemo(existsSync(own) ? own : (NxWorkspace.findManifest(name, manifest) ?? own));
                })
                .filter((at) => NxWorkspace.isWorkspacePath(NxWorkspace.relativize(realRoot, at))),
        );
    const platformInput = 'platform' in (context.nxJsonConfiguration.namedInputs ?? {}) ? ('platform' as const) : PLATFORM_INPUT;
    const outputs = new Map<string, Option.Option<readonly string[]>>();
    const limitsOf = (root: string) => Option.match(readJson(posix.join(NxWorkspace.normalizeRoot(root), 'package.json'), Limits), { onNone: () => ({ os: Array.empty<string>(), declared: Array.empty<string>() }), onSome: ({ os, ...held }) => ({ os, declared: WorkspaceDependencies.names(held) }) });
    const generatorAt = (root: string) => Option.liftPredicate(`./${posix.join(root, Generator.file)}`, (at) => existsSync(join(workspaceRoot, at)) && NxWorkspace.platforms(limitsOf(root).os).some((system) => system === process.platform)).pipe(Option.map((module) => ({ module })));
    const generatedBy = (manifest: string) =>
        outputs.getOrInsertComputed(manifest, () => {
            const root = rootOf(manifest);
            const made = Option.map(generatorAt(root), (generator) => Record.keys(Generator.load(workspaceRoot, [generator])).map((output) => resolveOutput(Generator.template(output), root)));
            const stated = Option.map(Record.get(readDeclaredTargets(root), codegen), (target) => Option.match(decodeStatedOutputs(target), { onNone: Array.empty<string>, onSome: ({ outputs: written }) => written.filter(Predicate.isString).map((template) => resolveOutput(template, root)) }));
            return Option.makeReducer(Array.getReadonlyReducerConcat<string>()).combine(made, stated);
        });
    const leading = new Map<string, boolean>();
    const leads = (at: string) => leading.getOrInsertComputed(ownerOf(at), (manifest) => Reach.from([manifest], linked).some((held) => Option.isSome(generatedBy(held))));
    const isGenerated = (at: string) => Option.exists(generatedBy(ownerOf(at)), (held) => held.some((output) => NxWorkspace.isContained(posix.relative(output, NxWorkspace.relativize(realRoot, realpathMemo(at))))));
    const loading = new Map<string, ReturnType<typeof resolveImports>>();
    const loads = (at: string) => loading.getOrInsertComputed(at, () => (isGenerated(at) ? { modules: [], missing: [] } : resolveImports(at, leads)));
    return {
        ...context,
        ...Struct.pick(memory(), ['cores', 'evaluations']),
        configFiles: files,
        pluginName,
        isProject,
        input: inputOf,
        readJson,
        readProjectName,
        resolveOutput,
        exec: () => memory().exec.getOrInsertComputed(workspaceRoot, (root) => getPackageManagerCommand(detectPackageManager(root), root).exec),
        executor: (n: string) => `${pluginName}:${n}`,
        nxExecutor: (n: string) => `${NxWorkspace.library.name}:${n}`,
        targetName: (v: string, part?: string) => resolveTargetName(raw, v, part),
        relativize: (abs: string) => NxWorkspace.relativize(workspaceRoot, abs),
        readDeclaredTargets,
        generatorAt,
        generates: (root: string) => Option.isSome(generatedBy(realpathMemo(join(workspaceRoot, root, 'package.json')))),
        codegen: ({ root, technology, generators, inputs = [] }: Pick<TargetRow, 'technology'> & { readonly root: string; readonly generators: Parameters<typeof Generator.load>[1]; readonly inputs?: NonNullable<TargetConfiguration['inputs']> }): { readonly row: TargetRow; readonly sources: readonly string[] } => {
            const home = NxWorkspace.normalizeRoot(root);
            const manifest = posix.join(home, 'package.json');
            const made = Generator.load(workspaceRoot, generators);
            const { guards } = Generator.Source;
            const sources = Generator.sources(made);
            const packages = sources.filter(guards.Package);
            const tasks = sources.filter(guards.Task);
            const { os, declared } = limitsOf(home);
            const isFolder = (at: string) => statSync(join(workspaceRoot, at), { throwIfNoEntry: false })?.isDirectory() === true;
            const glob = (at: string) => (isFolder(at) ? posix.join(escapeGlob(at), '**/*') : escapeGlob(at));
            const flake =
                packages.length === 0
                    ? []
                    : memory().flakes.getOrInsertComputed(workspaceRoot, () =>
                          Reach.from<string>(FLAKE, (at) =>
                              Array.match(
                                  (isFolder(at) ? readdirSync(join(workspaceRoot, at)).map((name) => join(at, name)) : [at]).filter((file) => file.endsWith('.nix')),
                                  {
                                      onEmpty: Array.empty<string>,
                                      onNonEmpty: (recipes) =>
                                          Array.fromIterable(execFileSync('nix-instantiate', ['--parse', ...recipes.map((recipe) => join(realRoot, recipe))], { encoding: 'utf-8' }).matchAll(new RegExp(`${RegExp.escape(realRoot)}[\\w+\\-.\\/]*`, 'gv')))
                                              .map(([path]) => NxWorkspace.relativize(realRoot, path))
                                              .filter(NxWorkspace.isWorkspacePath),
                                  },
                              ),
                          ).map(glob),
                      );
            const [folders, modules] = Array.partition(
                sources.filter(guards.File).map(({ path }) => posix.join(home, path)),
                Filter.fromPredicate(isFolder),
            );
            const links = folders.flatMap((at) => readdirSync(join(workspaceRoot, at), { recursive: true, withFileTypes: true }).flatMap((entry) => (entry.isSymbolicLink() ? [escapeGlob(NxWorkspace.relativize(realRoot, realpathMemo(join(entry.parentPath, entry.name))))] : [])));
            const read = imports({ workspaceRoot, files: modules, follow: true });
            const installed = Record.values(made).some((output) => output._tag === 'Tree' && output.tools.length > 0) ? imports({ workspaceRoot, file: manifest, specifiers: declared }).packages : [];
            const tracked = [...flake, ...folders.map(glob), ...links, ...read.files.map((at) => NxWorkspace.relativize(workspaceRoot, at))];
            const named = context.nxJsonConfiguration.namedInputs ?? {};
            return {
                row: {
                    name: codegen,
                    ...(technology !== undefined && { technology }),
                    modules: generators.map(({ module }) => NxWorkspace.relativize(workspaceRoot, createRequire(join(workspaceRoot, 'package.json')).resolve(module))),
                    target: {
                        executor: `${NxWorkspace.library.name}:codegen`,
                        cache: true,
                        options: { generators },
                        ...(tasks.length > 0 && { dependsOn: Array.dedupe(tasks.map(({ project, target }) => ({ projects: [project], target }))) }),
                        inputs: joinInputs([
                            ...inputs,
                            ...tracked.map((at) => posix.join('{workspaceRoot}', at)),
                            ...(os.length > 0 || packages.some(({ system }) => system === undefined) ? [platformInput] : []),
                            ...os.filter((name) => name in named),
                            ...sources.filter(guards.Project).map(({ name }) => ({ input: 'default', projects: [name] })),
                            ...tasks.map(({ output = '*' }) => ({ dependentTasksOutputFiles: `**/${output}` })),
                            { externalDependencies: [...read.packages, ...installed] },
                        ]),
                        outputs: Record.keys(made).map(Generator.template),
                        metadata: { description: `Generates ${Record.keys(made).join(', ')}` },
                    },
                },
                sources: tracked,
            };
        },
        generators: (readers: readonly Reader[]): Generators => {
            const entries = readers.map(({ modules }) => modules.map((at) => join(workspaceRoot, at)));
            const walks = entries.map((held) => Reach.from(held.filter(leads), (at) => loads(at).modules));
            const reached = Array.dedupe(walks.flat());
            return {
                sources: [
                    ...[...reached.filter((at) => !isGenerated(at)), ...Reach.from(Array.dedupe(entries.flat().map(ownerOf)), linked).flatMap((manifest) => [manifest, join(dirname(manifest), Generator.file)])].map((at) => escapeGlob(NxWorkspace.relativize(realRoot, realpathMemo(at)))),
                    ...Array.dedupe(reached.flatMap((at) => loads(at).missing)).flatMap((manifest) => (Option.isNone(generatedBy(manifest)) ? [posix.join(escapeGlob(rootOf(manifest)), '**/*')] : [])),
                ],
                projects: walks.map((walk) =>
                    Array.sort(
                        Array.dedupe(walk.flatMap((at) => (isGenerated(at) ? [ownerOf(at)] : loads(at).missing.filter((manifest) => Option.isSome(generatedBy(manifest)))))).map((manifest) => readProjectName(rootOf(manifest))),
                        Order.String,
                    ),
                ),
            };
        },
        env: (n: string) => Option.liftPredicate(process.env[n] ?? '', String.isNonEmpty),
        cacheRoot: NxWorkspace.relativize(workspaceRoot, resolve(workspaceRoot, process.env['CACHE_DIR'] ?? '.cache')),
        unregistered: (root: string, extraSources: readonly string[] = []): NodeResult => ({ sources: Array.dedupe([...PROJECT_MANIFESTS.map((n) => escapeGlob(posix.join(NxWorkspace.normalizeRoot(root), n))), ...NxWorkspace.MANIFESTS, ...extraSources]) }),
        glob: (globs: readonly string[], exclude: readonly string[] = []) =>
            Effect.forEach(globs, (p) => Effect.tryPromise({ try: () => globWithWorkspaceContext(workspaceRoot, [p, ...exclude.map((i) => (i.startsWith('!') ? i : `!${i}`))]), catch: (c) => new Cause.UnknownError(c, `workspace glob ${p}`) }), { concurrency: 'unbounded' }),
        platformInput,
        pack: (root: string, a: { readonly name: string; readonly outputPath: string; readonly projectName?: string; readonly dependsOn: readonly string[]; readonly metadata: NonNullable<TargetConfiguration['metadata']> }): TargetRow => {
            const folder = resolveOutput(a.outputPath, root, a.projectName);
            const inp = inputOf(root);
            return {
                verb: 'pack',
                release: true,
                target: { executor: `${NxWorkspace.library.name}:package`, cache: true, dependsOn: [...a.dependsOn], inputs: [inp, { dependentTasksOutputFiles: '**/*' }], outputs: [NxWorkspace.fileset(posix.join(folder, a.name))], options: { outputPath: folder, name: a.name }, metadata: a.metadata },
            };
        },
        install: ({ dependsOn, ...row }: { readonly dependsOn: readonly string[]; readonly options?: object; readonly metadata: NonNullable<TargetConfiguration['metadata']> }): TargetRow => ({
            verb: 'install',
            target: { executor: `${pluginName}:install`, dependsOn: [...dependsOn], inputs: [{ dependentTasksOutputFiles: '**/*' }], parallelism: false, ...row },
        }),
        publish: (
            row: Described &
                Pick<TargetConfiguration, 'weight'> & { readonly dependsOn?: readonly string[]; readonly files?: readonly string[] } & (
                    | { readonly executor?: never; readonly options: (typeof releasePublish)['options']['Encoded'] }
                    | { readonly executor: string; readonly options: object; readonly credentials: readonly string[] }
                ),
        ): TargetRow => ({
            ...Struct.pick(row, ['technology']),
            name: RELEASE_PUBLISH,
            target: {
                ...Struct.pick(row, ['weight']),
                executor: row.executor ?? `${NxWorkspace.library.name}:release-publish`,
                dependsOn: [`^${RELEASE_PUBLISH}`, ...(row.dependsOn ?? [])],
                ...(row.files !== undefined && { inputs: row.files.map((g) => ({ dependentTasksOutputFiles: g })) }),
                options: row.options,
                metadata: { ...describe(row, { options: { dryRun: true } }), credentials: (row.executor === undefined ? row.options.credentials : row.credentials) ?? [] },
            },
        }),
        upgrade: (row: Described & Pick<TargetConfiguration, 'parallelism' | 'weight'> & { readonly dependsOn?: NonNullable<TargetConfiguration['dependsOn']>; readonly inputs: NonNullable<TargetConfiguration['inputs']>; readonly options: (typeof upgrade)['options']['Encoded'] }): TargetRow => ({
            ...Struct.pick(row, ['technology']),
            verb: 'upgrade',
            target: { executor: `${NxWorkspace.library.name}:upgrade`, ...(row.dependsOn !== undefined && { dependsOn: [...row.dependsOn] }), ...Struct.pick(row, ['parallelism', 'weight']), inputs: [...row.inputs], options: row.options, metadata: describe(row, { options: { dryRun: true } }) },
        }),
    };
};

const Plugin = Object.assign(
    <Options, Encoded>(
        spec: ({ readonly name: string; readonly module?: string } | { readonly name?: string; readonly module: string }) & {
            readonly glob: string;
            readonly options: Schema.Codec<Options, Encoded>;
            readonly technology?: string;
            readonly versionActions?: string | true;
            readonly dependencies?: true | ((context: CreateDependenciesContext) => MaybeAsync<readonly RawProjectGraphDependency[]>);
            readonly hooks?: {
                readonly preTasksExecution?: (options: Options, context: Parameters<PreTasksExecution>[1] & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>;
                readonly postTasksExecution?: (options: Options, context: Parameters<PostTasksExecution>[1] & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>;
            };
            readonly nodes: (missed: Array.NonEmptyReadonlyArray<string>, context: PluginContext<Options>) => MaybeAsync<(file: string) => MaybeAsync<NodeResult | undefined>>;
        },
    ): NxPlugin<Encoded & TargetNames> => {
        const decodePluginOptions = Schema.decodeUnknownSync(spec.options);
        const decodeOptions = (raw: unknown) => {
            decodeTargetOverrides(Record.filter(Predicate.isObject(raw) ? raw : {}, (_, k) => k.endsWith('TargetName')));
            return decodePluginOptions(raw ?? {});
        };
        const pluginName = spec.name ?? (spec.module === undefined ? '' : NxWorkspace.readPackageManifest(spec.module).name);
        const versionActions = spec.versionActions === true ? `${pluginName}/version-actions` : spec.versionActions;
        const loadedDigests = new Map<string, string>();
        const inferredEdges = new Map<string, readonly RawProjectGraphDependency[]>();
        const dependencyKey = (root: string, options: (Encoded & TargetNames) | undefined) => hashObject([root, options ?? {}]);
        const { dependencies } = spec;

        const createDependencies: CreateDependencies<Encoded & TargetNames> | undefined =
            dependencies === undefined
                ? undefined
                : (raw, context: CreateDependenciesContext) =>
                      UndefinedOr.match(isPluginDisabled(pluginName) ? undefined : context, {
                          onUndefined: () => Promise.resolve(Array.empty<RawProjectGraphDependency>()),
                          onDefined: (active) => {
                              const names = createProjectRootMappingsFromProjectConfigurations(active.projects);
                              const findNode = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in active.projects || id in (active.externalNodes ?? {})));
                              const mapped = (inferredEdges.get(dependencyKey(active.workspaceRoot, raw)) ?? []).flatMap((e) =>
                                  Option.all({ source: findNode(e.source), target: findNode(e.target) }).pipe(
                                      Option.map(({ source, target }): RawProjectGraphDependency =>
                                          e.type === DependencyType.static && e.sourceFile !== undefined && active.fileMap.projectFileMap[source]?.some(({ file }) => file === e.sourceFile) !== true ? { source, target, type: DependencyType.implicit } : { ...e, source, target },
                                      ),
                                      Option.toArray,
                                  ),
                              );
                              return dependencies === true ? Promise.resolve(mapped) : Effect.runPromise(toEffect(dependencies(active))).then((extra) => [...mapped, ...extra]);
                          },
                      });

        const hook =
            <Context>(run: (options: Options, context: Context & Pick<PluginContext<Options>, 'targetName'>) => MaybeAsync<void>) =>
            (raw: (Encoded & TargetNames) | undefined, context: Context) =>
                isPluginDisabled(pluginName) ? Promise.resolve() : Effect.runPromise(toEffect(run(decodeOptions(raw), { ...context, targetName: (v, part) => resolveTargetName(raw, v, part) })));

        const runNodes = Effect.fnUntraced(function* (files: Array.NonEmptyReadonlyArray<string>, raw: (Encoded & TargetNames) | undefined, context: CreateNodesContext) {
            const { workspaceRoot } = context;
            const cachePrefix = NxWorkspace.dataDirectory(workspaceRoot, NxWorkspace.slug(pluginName));
            const envGen = getDaemonClientEnvGeneration();
            const cachePath = `${cachePrefix}.hash`;
            const cache = new PluginCache<
                StampTrackers & { readonly code: string; readonly stamp: string; readonly result: CreateNodesResult; readonly warnings: readonly string[]; readonly edges: readonly RawProjectGraphDependency[]; readonly readers: readonly Reader[]; readonly generators?: Generators & { readonly stamp: string } }
            >(cachePath);
            const digest = UndefinedOr.match(spec.module, {
                onUndefined: () => hashArray([pluginName, NxWorkspace.library.version ?? '']),
                onDefined: (url) => {
                    const digestCache = new PluginCache<typeof DigestEntry.Encoded>(`${cachePrefix}-digest.hash`);
                    const manifest = NxWorkspace.findManifest(url);
                    const portable = (at: string) => Option.getOrElse(Option.liftPredicate(NxWorkspace.relativize(workspaceRoot, at), NxWorkspace.isWorkspacePath), () => at);
                    const source = fileURLToPath(url);
                    const entry = portable(source);
                    const manifestPortable = UndefinedOr.map(manifest, portable);
                    const manifestHash = manifest === undefined ? '' : (hashFileMemo(manifest) ?? '');
                    return decodeDigestCache(digestCache.get(entry)).pipe(
                        Option.filter((e) => e.manifest === manifestPortable && e.manifestHash === manifestHash && e.files.every((f, i) => hashFileMemo(isAbsolute(f) ? f : join(workspaceRoot, f)) === e.hashes[i])),
                        Option.match({
                            onSome: Struct.get('code'),
                            onNone: () => {
                                const owner = UndefinedOr.map(manifest, dirname);
                                const { files: loaded, installed } = imports({
                                    workspaceRoot,
                                    files: [source, ...Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(url).resolve)('#/worker')), import.meta.filename],
                                    follow: (at: string) => !realpathMemo(at).split(sep).includes('node_modules') || (owner !== undefined && NxWorkspace.isContained(relative(owner, at))),
                                });
                                const read = [...loaded.filter((at) => !at.endsWith('/**/*')), ...installed];
                                const hashes = read.map(hashFileMemo);
                                const code = hashArray([pluginName, NxWorkspace.library.version ?? '', manifestHash, ...hashes.map((h) => h ?? '')]);
                                digestCache.set(entry, { files: read.map(portable), hashes, ...(manifestPortable !== undefined && { manifest: manifestPortable }), manifestHash, code });
                                (getDaemonClientEnvGeneration() === envGen ? [digestCache] : []).forEach((h) => h.writeToDisk());
                                return code;
                            },
                        }),
                    );
                },
            });
            const current = digest === loadedDigests.getOrInsertComputed(workspaceRoot, () => digest);
            const scope = `${hashObject({ root: NxWorkspace.relativize(dirname(cachePath), workspaceRoot), options: raw ?? {}, cores: memory().cores, namedInputs: context.nxJsonConfiguration.namedInputs ?? {} })}/`;
            const keyFor = (file: string) => scope + normalizePath(file);
            const candidates = current
                ? files.flatMap((file) =>
                      Array.fromNullishOr(cache.get(keyFor(file)))
                          .filter(({ code }) => code === digest)
                          .map((entry) => ({ file, entry })),
                  )
                : [];
            const stamps = yield* computeStamps(workspaceRoot, candidates.map(Struct.get('entry')));
            const hits = new Map(candidates.flatMap(({ file, entry }, i) => (entry.stamp === stamps[i] ? [[file, entry] as const] : [])));
            const isProject = (root: string) => {
                const folder = NxWorkspace.normalizeRoot(root);
                const manifest = posix.join(folder, 'package.json');
                const matches = memory().workspaceMatcher.getOrInsertComputed(workspaceRoot, () => buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file)))));
                return existsSync(join(workspaceRoot, folder, 'project.json')) || (matches(manifest) && existsSync(join(workspaceRoot, manifest)));
            };
            const nodeContext = makePluginContext({ context, files, pluginName, raw, isProject });
            const { readings, errors } = yield* Array.match(
                files.filter((file) => !hits.has(file)),
                {
                    onEmpty: () => Effect.succeed({ readings: Array.empty<{ readonly file: string; readonly stated: NodeResult }>(), errors: Array.empty<[string, Error]>() }),
                    onNonEmpty: Effect.fnUntraced(function* (missed) {
                        const node = yield* toEffect(spec.nodes(missed, { ...nodeContext, options: decodeOptions(raw) }));
                        const [found, failed] = yield* Effect.partition(
                            missed,
                            (file) =>
                                Effect.suspend(() => toEffect(node(file))).pipe(
                                    Effect.map((stated): { readonly file: string; readonly stated: NodeResult } => ({ file, stated: stated ?? {} })),
                                    Effect.sandbox,
                                    Effect.mapError((cause): [string, Error] => {
                                        const s = Cause.squash(cause);
                                        const e = Error.isError(s) ? s : new Cause.UnknownError(s);
                                        return [file, e.cause === undefined ? e : new Cause.UnknownError(e, `${e.message} (cause: ${Formatter.format(e.cause)})`)];
                                    }),
                                ),
                            { concurrency: 'unbounded' },
                        );
                        return { readings: found, errors: failed };
                    }),
                },
            );
            const { closures } = memory();
            const evaluated = readings.map(({ file, stated }) => {
                const own = Record.toEntries(stated.projects ?? {}).map(([root, project]) => {
                    const { clean, release, metadata } = project;
                    const rows = (Array.isArray<ProjectDefinition['targets']>(project.targets) ? project.targets : Record.toEntries(project.targets ?? {}).map(([name, target]): TargetRow => ({ name, target }))).flatMap((row) => {
                        const { executor } = row.target;
                        const options: unknown = row.target.options;
                        const verb = row.verb ?? row.name;
                        const technology = row.technology === undefined ? spec.technology : row.technology;
                        const part = row.merge === true ? [technology, row.variant].filter(Predicate.isNotNullish).join('-') : undefined;
                        const place = (operation: string) => (row.verb === undefined ? { name: row.name } : { name: resolveTargetName(raw, operation, part), ...(part !== undefined && { joined: resolveTargetName(raw, operation) }) });
                        const suite = SUITES.has(verb);
                        const launch = (suite || verb === 'bench' || row.channels !== undefined) && executor !== undefined && !executor.startsWith('nx:');
                        const settings = { ...((launch || verb === 'check') && executor === RUN && { keepGoing: true }), ...(Predicate.isObject(options) && options), ...(row.channels !== undefined && { channels: row.channels }) };
                        const whole = { ...row.target, ...(Struct.keys(settings).length > 0 && { options: settings }) };
                        const base = executor !== undefined && SEQUENCED_EXECUTORS.has(executor) ? spreadTarget(whole) : whole;
                        const annotated = { ...(row.technology !== undefined && row.technology !== null && { technologies: [row.technology] }), ...((row.platforms?.length ?? 0) > 0 && { platforms: row.platforms }), ...base.metadata };
                        const policy = { module: `${NxWorkspace.library.name}/launch`, ...Struct.pick(row, ['sampling', 'toolchain']) };
                        const details = launch ? { ...annotated, launch: policy } : annotated;
                        const entry = { ...place(verb), target: { ...base, ...(Struct.keys(details).length > 0 && { metadata: details }) }, release: row.release === true, suppressed: row.technology === null, modules: row.modules ?? [] };
                        return launch && suite && row.sampling !== undefined ? [entry, { ...entry, ...place('explore'), target: { ...base, cache: false, metadata: { ...annotated, launch: { ...policy, fresh: true } } } }] : [entry];
                    });
                    const merged = Array.reduce(rows, Record.empty<string, TargetConfiguration>(), (held, { name, target }) => ({
                        ...held,
                        [name]: Option.match(Record.get(held, name), {
                            onNone: () => target,
                            onSome: (earlier): TargetConfiguration => {
                                const same = earlier.executor !== undefined && earlier.executor === target.executor;
                                const next = mergeTargetConfigurations(same ? spreadTarget(target, true) : target, earlier, undefined, undefined, undefined, false);
                                const technologies = Array.dedupe([...(earlier.metadata?.technologies ?? []), ...(target.metadata?.technologies ?? [])]);
                                const descriptions = Array.dedupe([earlier, target].flatMap((described) => Array.fromNullishOr(described.metadata?.description)));
                                return {
                                    ...next,
                                    ...(next.dependsOn !== undefined && { dependsOn: Array.dedupe(next.dependsOn) }),
                                    ...((technologies.length > 0 || descriptions.length > 0) && { metadata: { ...next.metadata, ...(technologies.length > 0 && { technologies }), ...(descriptions.length > 0 && { description: descriptions.join('. ') }) } }),
                                    ...(same && (earlier.parallelism === false || target.parallelism === false) && { parallelism: false }),
                                };
                            },
                        }),
                    }));
                    const declared = Record.map(merged, (target): TargetConfiguration => {
                        const states = Array.filterMap([target.options, ...Record.values<string, unknown>(target.configurations ?? {})], Filter.fromPredicateOption(decodeStatedOutputs));
                        return { ...(states.length > 0 && { outputs: Array.dedupe(states.flatMap(({ outputs }) => outputs.keys().toArray())).map((i) => `{options.outputs.${i}}`) }), ...target };
                    });
                    const releaseTargets = Array.dedupe(rows.filter(Struct.get('release')).map(Struct.get('name')));
                    const cleaned: CleanContribution = clean ?? {};
                    const cacheExtras = [cleaned.cacheCommands, cleaned.cachePatterns].some((l) => (l?.length ?? 0) > 0);
                    const cacheBase = Predicate.isObject(cleaned.configurations?.['cache']) ? cleaned.configurations['cache'] : undefined;
                    const cleanOptions = Struct.omit(cleaned, CLEAN_TARGET_FIELDS);
                    const cleanConfigs = cleaned.configurations !== undefined || cacheExtras || cacheBase !== undefined ? { ...cleaned.configurations, ...((cacheExtras || cacheBase !== undefined) && { cache: { ...(cacheExtras && { cache: true }), ...cacheBase } }) } : undefined;
                    const cleanBase: TargetConfiguration = { executor: `${NxWorkspace.library.name}:clean`, ...Struct.pick(cleaned, ['dependsOn', 'parallelism', 'metadata']), ...(Struct.keys(cleanOptions).length > 0 && { options: cleanOptions }), ...(cleanConfigs !== undefined && { configurations: cleanConfigs }) };
                    const extra: Record.ReadonlyRecord<string, TargetConfiguration> = {
                        ...(releaseTargets.length > 0 && { [resolveTargetName(raw, 'attach')]: { executor: `${NxWorkspace.library.name}:attach`, dependsOn: extendDependencies(releaseTargets), inputs: ['...', { dependentTasksOutputFiles: '**/*' }], configurations: { release: {} } } }),
                        ...((Record.values(declared).some(({ outputs }) => outputs !== undefined && outputs.length > 0) || clean !== undefined) && { [resolveTargetName(raw, 'clean')]: { ...spreadTarget(cleanBase), inputs: [] } }),
                    };
                    const combined = Record.union(declared, extra, mergeTargetConfigurations);
                    const suppressed = new Set(rows.filter(Struct.get('suppressed')).map(Struct.get('name')));
                    const resolvedRelease = release !== undefined && versionActions !== undefined && release.version?.versionActions === undefined ? { ...release, version: { versionActions, ...release.version } } : release;
                    const hasRelease = resolvedRelease !== undefined && Struct.keys(resolvedRelease).length > 0;
                    const finalizedRows = Record.toEntries(combined).map(([name, target]) => {
                        const row = Option.liftPredicate(target, (held) => held.executor === RUN && held.metadata?.['launch'] === undefined).pipe(
                            Option.flatMap(({ options, configurations = {} }) => Option.all({ options: singleCommand(options), configurations: Option.all(Record.map(configurations, (held: object) => (Record.isEmptyRecord({ ...held }) ? Option.some(held) : singleCommand(held)))) })),
                            Option.match({ onNone: () => target, onSome: ({ options, configurations }) => ({ ...target, executor: NX_RUN, options, ...(target.configurations !== undefined && { configurations }) }) }),
                        );
                        const quoted = row.executor === NX_RUN ? Struct.evolve(row, { options: quoteCommands, configurations: (held = {}) => Record.map(held, quoteCommands) }) : row;
                        const states = [quoted.options, ...Record.values<string, unknown>(quoted.configurations ?? {})];
                        const targetClosures = Array.dedupe([...states.flatMap((options) => executors({ executor: quoted.executor, options })), ...Option.toArray(decodePolicy(quoted.metadata?.['launch'])).map(Struct.get('module'))]).map((specifier) =>
                            closures.getOrInsertComputed(specifier, () => implementation({ workspaceRoot, specifier, isProject })),
                        );
                        const folders = Array.dedupe(targetClosures.flatMap(Struct.get('folders')));
                        const ownModules = [...folders.map((at) => posix.join(at, '**/*')), ...Array.dedupe(targetClosures.flatMap(Struct.get('files'))).filter((held) => !folders.some((at) => NxWorkspace.isContained(posix.relative(at, held))))];
                        const moduleInputs = ownModules.map((at) => posix.join('{workspaceRoot}', at));
                        const external = Array.dedupe(targetClosures.flatMap(Struct.get('packages')));
                        const runs = (quoted.executor ?? quoted.command) !== undefined;
                        const declaredInputs = quoted.inputs ?? (moduleInputs.length > 0 || external.length > 0 ? ['default', '^default'] : undefined);
                        const inputs = declaredInputs === undefined || Array.isReadonlyArrayEmpty(declaredInputs) ? declaredInputs : joinInputs([...declaredInputs, ...(runs ? [{ externalDependencies: external }] : []), ...moduleInputs]);
                        const configured: TargetConfiguration = hasRelease && name === RELEASE_PUBLISH ? { ...quoted, configurations: { release: {}, ...quoted.configurations } } : quoted;
                        const tech = spec.technology !== undefined && !suppressed.has(name) && configured.metadata?.technologies === undefined ? { metadata: { technologies: [spec.technology], ...configured.metadata } } : {};
                        return { name, target: { ...configured, ...(inputs !== undefined && { inputs }), ...tech } satisfies TargetConfiguration, ownModules };
                    });
                    const finalized = Record.fromEntries(finalizedRows.map(({ name, target }) => [name, target] as const));
                    const joins = Record.map(
                        Array.groupBy(
                            Array.dedupeWith(
                                rows.flatMap(({ name, joined }) => (joined === undefined ? [] : [{ name, joined }])),
                                (l, r) => l.name === r.name,
                            ),
                            Struct.get('joined'),
                        ),
                        (members, joined): TargetConfiguration => {
                            const required = (finalized[joined]?.dependsOn ?? []).filter(Predicate.isString);
                            const held = [...members.map(Struct.get('name')), ...required].flatMap((name) => Option.toArray(Record.get(finalized, name)));
                            const selectable = Record.fromIterableWith(Array.dedupe(held.flatMap(({ configurations = {} }) => Record.keys(configurations))), (configuration) => [configuration, {}] as const);
                            const technologies = Array.dedupe(held.flatMap((target) => target.metadata?.technologies ?? []));
                            const { selfInputs, depsInputs, projectInputs, depsFilesets, depsOutputs } = splitInputsIntoSelfAndDependencies(
                                held.flatMap(({ inputs = ['default', '^default'] }) => inputs),
                                { default: ['{projectRoot}/**/*'], ...getNamedInputs(join(workspaceRoot, root), context), ...project.namedInputs },
                            );
                            const selection = joinInputs([...selfInputs.filter((each) => ('fileset' in each ? !each.fileset.startsWith('!') : 'json' in each || 'externalDependencies' in each)), ...depsInputs, ...projectInputs, ...depsFilesets, ...depsOutputs.map((each) => ({ ...each, transitive: true }))]);
                            return { executor: 'nx:noop', dependsOn: [{ target: `${joined}--*`, params: 'forward' }], inputs: extendDependencies(selection), ...(!Record.isEmptyRecord(selectable) && { configurations: selectable }), ...(technologies.length > 0 && { metadata: { technologies } }) };
                        },
                    );
                    const targets = Record.union(joins, finalized, (joining, contributed) => mergeTargetConfigurations(contributed, joining));
                    const platforms = decodePlatforms(metadata?.['platforms']).pipe(
                        Option.map((h) => Array.sort(Array.dedupe(h.filter(isPlatform)), Order.String)),
                        Option.filter((h) => h.length < NxWorkspace.Platform.literals.length),
                    );
                    const described: NonNullable<ProjectConfiguration['metadata']> = { ...Struct.omit(metadata ?? {}, ['platforms']), ...Option.match(platforms, { onNone: () => ({}), onSome: (h) => ({ platforms: h }) }) };
                    const rest = { ...Struct.omit(project, ['targets', 'clean', 'release', 'metadata']), ...(Struct.keys(described).length > 0 && { metadata: described }) };
                    const techMeta = spec.technology !== undefined && rest.metadata?.technologies === undefined ? { metadata: { technologies: [spec.technology], ...rest.metadata } } : {};
                    const tags = Array.dedupe([...(rest.tags ?? []), ...(hasRelease ? ['release'] : [])]);
                    const out: Omit<ProjectConfiguration, 'root'> = { ...rest, ...(tags.length > 0 && { tags }), ...(hasRelease && { release: resolvedRelease }), ...techMeta, ...(Struct.keys(targets).length > 0 && { targets }) };
                    return { root, moduleFiles: Array.dedupe(finalizedRows.flatMap(Struct.get('ownModules'))), project: out, readers: rows.flatMap(({ name, modules }) => (modules.length > 0 ? [{ root, target: name, modules }] : [])) };
                });
                const configured = Record.fromEntries(own.map(({ root, project }) => [root, project] as const));
                const result: CreateNodesResult = { ...(Struct.keys(configured).length > 0 && { projects: configured }), ...(stated.externalNodes !== undefined && Struct.keys(stated.externalNodes).length > 0 && { externalNodes: { ...stated.externalNodes } }) };
                const sources = Array.dedupe([...(stated.sources ?? []), ...own.flatMap(({ root, moduleFiles }) => [...PROJECT_MANIFESTS.map((n) => escapeGlob(posix.join(root, n))), ...moduleFiles])]);
                const lists = { listings: Array.dedupe(stated.listings ?? []), installed: Array.dedupe(stated.installed ?? []), environment: Array.dedupe(['CACHE_DIR', ...(stated.environment ?? [])]), ...(stated.executables !== undefined && { executables: Array.dedupe(stated.executables) }) };
                return { file, cacheable: Array.isReadonlyArrayNonEmpty(stated.sources ?? []), entry: { result, sources, ...lists, warnings: stated.warnings ?? [], edges: stated.edges ?? [], readers: own.flatMap(Struct.get('readers')) } };
            });
            const evaluatedByFile = new Map(evaluated.map(({ file, entry }) => [file, entry] as const));
            const ordered = files.flatMap((file) => Array.fromNullishOr(hits.get(file) ?? evaluatedByFile.get(file)).map((entry) => [file, entry] as const));
            ordered.flatMap(([, entry]) => entry.warnings).forEach((warning) => emitPluginWorkerLog('warn', warning));
            inferredEdges.set(
                dependencyKey(workspaceRoot, raw),
                ordered.flatMap(([, entry]) => entry.edges),
            );
            const reading = ordered.flatMap(([file, { readers }]) => (readers.length > 0 ? [{ file, readers, generators: hits.get(file)?.generators }] : []));
            const stampGenerators = (held: readonly (Generators | undefined)[]) =>
                computeStamps(
                    workspaceRoot,
                    held.map((generators) => ({ sources: generators?.sources ?? [], listings: [], installed: [], environment: [] })),
                );
            const heldStamps = yield* stampGenerators(reading.map(Struct.get('generators')));
            const moved = reading.filter(({ generators }, i) => generators === undefined || generators.stamp !== heldStamps[i]).map(({ file, readers }) => ({ file, generators: nodeContext.generators(readers) }));
            const scheduled = new Map([...reading, ...moved].map(({ file, generators }) => [file, generators?.projects ?? []] as const));
            const freshEntries = evaluated.filter(({ cacheable }) => current && cacheable);
            const freshStamps = yield* computeStamps(workspaceRoot, freshEntries.map(Struct.get('entry')));
            freshEntries.forEach(({ file, entry }, i) => {
                cache.set(keyFor(file), { code: digest, stamp: freshStamps[i] ?? '', ...entry });
            });
            const movedStamps = yield* stampGenerators(moved.map(Struct.get('generators')));
            moved.forEach(({ file, generators }, i) => {
                Array.fromNullishOr(cache.get(keyFor(file))).forEach((entry) => {
                    cache.set(keyFor(file), { ...entry, generators: { ...generators, stamp: movedStamps[i] ?? '' } });
                });
            });
            const activeKeys = new Set(files.map(keyFor));
            const { entries, accessOrder } = cache.toSerializable();
            const keep = (k: string) => !k.startsWith(scope) || activeKeys.has(k);
            const pruned = Record.filter(entries, (_, k) => keep(k));
            const dirty = freshEntries.length > 0 || (current && moved.length > 0) || Struct.keys(pruned).length < Struct.keys(entries).length;
            yield* Effect.when(
                Effect.sync(() => new PluginCache(cachePath, pruned, accessOrder.filter(keep)).writeToDisk()),
                Effect.succeed(dirty && getDaemonClientEnvGeneration() === envGen),
            );
            const codegen = nodeContext.targetName('codegen');
            const results: CreateNodesResultArray = ordered.map(([file, { result, readers }]) => [
                file,
                Array.reduce(Array.zip(readers, scheduled.get(file) ?? []), result, (held, [{ root, target }, projects]) => {
                    const project = held.projects?.[root];
                    const row = project?.targets?.[target];
                    return projects.length === 0 || row === undefined ? held : { ...held, projects: { ...held.projects, [root]: { ...project, targets: { ...project?.targets, [target]: { ...row, dependsOn: [...(row.dependsOn ?? ['...']), { projects: [...projects], target: codegen }] } } } } };
                }),
            ]);
            return Array.isReadonlyArrayNonEmpty(errors) ? yield* Effect.die(new AggregateCreateNodesError(errors, results)) : results;
        });

        const preTasksExecution = UndefinedOr.map(spec.hooks?.preTasksExecution, (fn) => hook<Parameters<PreTasksExecution>[1]>(fn));
        const postTasksExecution = UndefinedOr.map(spec.hooks?.postTasksExecution, (fn) => hook<Parameters<PostTasksExecution>[1]>(fn));
        const createNodes: CreateNodes<Encoded & TargetNames> = [
            spec.glob,
            (files, raw, context) => {
                inferredEdges.delete(dependencyKey(context.workspaceRoot, raw));
                return Array.match(isPluginDisabled(pluginName) ? [] : files, {
                    onEmpty: () => Promise.resolve(Array.empty<readonly [string, CreateNodesResult]>()),
                    onNonEmpty: (matched) => {
                        const graph = graphs.getOrInsertComputed(context.nxJsonConfiguration, () => new Map()).getOrInsertComputed(context.workspaceRoot, () => createGraphMemory());
                        return activeGraph.run(graph, () => Effect.runPromise(runNodes(matched, raw, context)));
                    },
                });
            },
        ];
        return { name: pluginName, createNodes, ...(createDependencies !== undefined && { createDependencies }), ...(preTasksExecution !== undefined && { preTasksExecution }), ...(postTasksExecution !== undefined && { postTasksExecution }) };
    },
    {
        imports,
        executors,
        implementation,
        configInputs,
        joinInputs,
        hasConfig,
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
        help: (command: string, ...args: readonly string[]) => ({ command, example: Array.match(args, { onEmpty: () => ({}), onNonEmpty: (held) => ({ args: [...held] }) }) }),
        config: Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(
            spec: Pick<Parameters<typeof evaluate<S>>[0], 'worker' | 'reply' | 'task' | 'fresh'> &
                Pick<Parameters<typeof imports>[0], 'specifiers' | 'generated'> &
                Pick<Parameters<typeof configInputs>[0], 'folders' | 'codegen'> & { readonly context: Pick<PluginContext<unknown>, 'workspaceRoot' | 'input'>; readonly file: string; readonly extraSources?: readonly string[] },
        ) {
            const { context, file, worker, reply, specifiers = [], task = { file }, fresh, folders, codegen, generated, extraSources = [] } = spec;
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            const { workspaceRoot } = context;
            const evaluated = yield* evaluate({ worker, reply, task, ...(fresh !== undefined && { fresh }), source: { workspaceRoot, file } });
            const deps = imports({ workspaceRoot, file, files: evaluated.loaded, specifiers, ...(generated !== undefined && { generated }) });
            const inputs = configInputs({ workspaceRoot, root, input: context.input(root), loaded: evaluated.loaded, packages: deps.packages, folders: folders ?? [root], ...(codegen !== undefined && { codegen }) });
            return { root, evaluated, ...deps, ...inputs, sources: Array.dedupe([...evaluated.loaded, ...inputs.tsconfigs, ...extraSources].map(escapeGlob)) };
        }),
        bench: (context: Pick<PluginContext<unknown>, 'executor'>, spec: Described & Pick<TargetConfiguration, 'executor' | 'dependsOn' | 'inputs' | 'outputs' | 'configurations' | 'weight'> & Pick<TargetRow, 'modules' | 'toolchain'> & { readonly options?: Record.ReadonlyRecord<string, unknown> }): TargetRow => {
            const target: TargetConfiguration = { ...Struct.pick(spec, ['dependsOn', 'inputs', 'outputs', 'configurations', 'weight']), executor: spec.executor ?? context.executor('bench'), parallelism: false, options: spec.options ?? {}, metadata: describe(spec) };
            return { verb: 'bench', ...Struct.pick(spec, ['technology', 'modules', 'toolchain']), target };
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Plugin };
