import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { cwd } from 'node:process';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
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
    DependencyType,
    detectPackageManager,
    hashArray,
    normalizePath,
    type RawProjectGraphDependency,
    readJsonFile,
    type TargetConfiguration,
} from '@nx/devkit';
import {
    buildPackageJsonPatterns,
    buildPackageJsonWorkspacesMatcher,
    createProjectRootMappingsFromProjectConfigurations,
    findProjectForPath,
    getDaemonClientEnvGeneration,
    getNamedInputs,
    hashFile,
    hashObject,
    mergeTargetConfigurations,
    type PackageJson,
    PluginCache,
    parseExecutor,
    readModulePackageJson,
} from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Cause, Clock, Context, Effect, Equal, FileSystem, Function, flow, identity, MutableRef, Option, Predicate, Record, Result, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { findImports } from 'nx/src/native';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import collection from '#/executors.json' with { type: 'json' };
import { inside, within } from '#/files';
import plugin from '#/package.json' with { type: 'json' };
import { request, run } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Workspace = ReturnType<typeof openWorkspace>;
type Parse = (file: string, text: string) => { readonly module: { readonly staticImports: readonly { readonly moduleRequest: { readonly value: string }; readonly entries: readonly { readonly isType: boolean }[] }[] } };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.fromJsonString(Schema.Struct({ name: Schema.String })).annotate({ description: 'The name field of a package.json' });

const Answered = Schema.Struct({ reply: Schema.Unknown, loaded: Schema.Array(Schema.String), imports: Schema.Array(Schema.Tuple([Schema.String, Schema.String])) });

// --- [SERVICES] ------------------------------------------------------------------------

const Root = Context.Reference<string>('@rasm/nx/Root', { defaultValue: cwd });
const evaluated = Effect.runSync(Clock.currentTimeMillis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashable = (at: string) => within(at) && at !== getRootTsConfigFileName();

const resolveImports = (workspaceRoot: string, files: readonly string[], seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const expressions = findImports({ [workspaceRoot]: [...files] }).flatMap(({ file, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => ({ file, specifier })));
    const resolutions = expressions.map(({ file, specifier }) => Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => UndefinedOr.liftThrowable(findPackageJSON)(specifier, file) }));
    const [modules, unresolved] = Array.partition(resolutions, identity);
    const held = (at: string) => isAbsolute(at) && within(relative(workspaceRoot, at));
    const next = Array.dedupe(modules).filter((at) => held(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathSync(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? resolveImports(workspaceRoot, next, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(held).map((folder) => join(folder, '**/*')), ...rest];
};

const caching = Effect.fnUntraced(function* <C extends { readonly sources: readonly string[]; readonly installed?: readonly string[] }, X = never>({
    name,
    modules,
    options,
    extra = () => Effect.succeed([]),
    keep = ({ sources, installed = [] }) => sources.length + installed.length > 0,
}: {
    readonly name: string;
    readonly modules: readonly string[];
    readonly options?: unknown;
    readonly extra?: (entry: C, root: string) => Effect.Effect<readonly string[], X>;
    readonly keep?: (entry: C) => boolean;
}) {
    const root = yield* Root;
    const files = [import.meta.filename, ...modules.map((module) => fileURLToPath(module))];
    const digest = hashArray([...files.flatMap((file) => Array.fromNullishOr(hashFile(file))), hashObject({ options })]);
    const current = yield* Effect.sync(() => files.every((file) => statSync(file).mtimeMs <= evaluated));
    const [stored, environment] = [MutableRef.make(false), getDaemonClientEnvGeneration()];
    const cache = yield* Effect.acquireRelease(
        Effect.sync(() => new PluginCache<readonly (C & { readonly stamp: string })[]>(join(workspaceDataDirectoryForWorkspace(root), name))),
        (opened) => Effect.sync(() => opened.writeToDisk()).pipe(Effect.when(Effect.sync(() => MutableRef.get(stored) && getDaemonClientEnvGeneration() === environment))),
    );
    const slot = (key: string) => hashArray([root, digest, key]);
    const cached = (key: string) => (current ? (cache.get(slot(key)) ?? []) : []);
    const sourced = (entries: readonly C[]) =>
        Array.match(
            entries.filter(({ sources }) => Array.isReadonlyArrayNonEmpty(sources)),
            {
                onEmpty: () => Effect.succeed(new Map<C, string>()),
                onNonEmpty: (held) =>
                    Effect.map(
                        Effect.promise(() =>
                            hashMultiGlobWithWorkspaceContext(
                                root,
                                held.map(({ sources }) => [...sources]),
                            ),
                        ),
                        (hashes) => new Map(Array.zip(held, hashes)),
                    ),
            },
        );
    const stamp = (hashed: ReadonlyMap<C, string>) => (entry: C) => Effect.map(extra(entry, root), (more) => hashArray([hashed.get(entry) ?? hashArray([]), ...(entry.installed ?? []).flatMap((at) => [at, ...Array.fromNullishOr(hashFile(at))]), ...more]));
    const held = (hashed: ReadonlyMap<C, string>) => (key: string) => Effect.findFirst(cached(key), (entry) => Effect.map(stamp(hashed)(entry), Equal.equals(entry.stamp)));
    const store = (key: string) =>
        Effect.fnUntraced(function* (read: C) {
            const entry = { ...read, stamp: yield* Effect.flatMap(sourced([read]), (hashed) => stamp(hashed)(read)) };
            yield* Effect.when(
                Effect.sync(() => {
                    cache.set(slot(key), [entry, ...Array.take(cache.get(slot(key)) ?? [], 1)]);
                    MutableRef.set(stored, true);
                }),
                Effect.succeed(current && keep(read)),
            );
            return entry;
        });
    const sorted = ([key, entry]: readonly [string, Option.Option<C & { readonly stamp: string }>]) => Option.match(entry, { onNone: () => Result.fail(key), onSome: (hit) => Result.succeed([key, Result.succeed(hit)] as const) });
    const renewed = <F>([key, result]: readonly [string, Result.Result<C, F>]): Effect.Effect<Result.Result<C & { readonly stamp: string }, F>, X> => Result.match(result, { onFailure: (failure) => Effect.succeed(Result.fail(failure)), onSuccess: flow(store(key), Effect.map(Result.succeed)) });
    const recall = <E, R>(key: string, fresh: Effect.Effect<C, E, R>) =>
        sourced(cached(key)).pipe(
            Effect.flatMap((hashed) => held(hashed)(key)),
            Effect.flatMap(Option.match({ onSome: Effect.succeed, onNone: () => Effect.flatMap(fresh, store(key)) })),
        );
    const recallAll = Effect.fnUntraced(function* <F, E, R>(keys: readonly string[], fresh: (missed: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<ReadonlyMap<string, Result.Result<C, F>>, E, R>) {
        const hashed = yield* sourced(keys.flatMap(cached));
        const found = yield* Effect.forEach(keys, held(hashed), { concurrency: 'unbounded' });
        const [kept, missed] = Array.partition(Array.zip(keys, found), sorted);
        const read = yield* Array.match(missed, { onEmpty: () => Effect.succeed(new Map<string, Result.Result<C, F>>()), onNonEmpty: fresh });
        const results = yield* Effect.forEach(read, renewed, { concurrency: 'unbounded' });
        return new Map<string, Result.Result<C & { readonly stamp: string }, F>>([...kept, ...Array.zip([...read.keys()], results)]);
    });
    return { recall, recallAll };
});

const parsed = Effect.fnUntraced(function* (parse: Parse, workspaceRoot: string, files: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const read = yield* Effect.forEach(files, (at) => Effect.map(fs.readFileString(join(workspaceRoot, at)), (text) => [parse(at, text).module.staticImports, join(workspaceRoot, at)] as const), { concurrency: 'unbounded' });
    return read.flatMap(([statements, from]) => statements.filter(({ entries }) => entries.length === 0 || !entries.every(Struct.get('isType'))).map(({ moduleRequest }) => [moduleRequest.value, from] as const));
});

const required = Effect.fnUntraced(function* (imports: readonly (readonly [specifier: string, from: string])[]) {
    const fs = yield* FileSystem.FileSystem;
    const installed = Array.dedupe(Array.filterMap(imports, ([specifier, from]) => (specifier.startsWith('.') || specifier.startsWith('#') || isAbsolute(specifier) || URL.canParse(specifier) ? Result.failVoid : Result.fromNullishOr(UndefinedOr.liftThrowable(findPackageJSON)(specifier, from), Function.constVoid))));
    const manifests = yield* Effect.forEach(installed, (at) => fs.realPath(at), { concurrency: 'unbounded' });
    const read = yield* Effect.forEach(Array.dedupe(manifests), (at) => Effect.map(Effect.flatMap(fs.readFileString(at), Schema.decodeEffect(Named)), ({ name }) => (at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name))), { concurrency: 'unbounded' });
    const [packages, linked] = Array.partition(read, identity);
    return { packages: Array.dedupe(packages), linked: Array.dedupe(linked), installed };
});

const aggregates = (targets: Readonly<Record<string, TargetConfiguration>>): Record<string, TargetConfiguration> => {
    const rows = Record.toEntries(targets).filter(([name, { executor, command, inputs }]) => name.includes('--') && (inputs ?? executor ?? command) !== undefined);
    return Record.map(
        Array.groupBy(rows, ([name]) => name.slice(0, name.indexOf('--'))),
        (members, verb) => ({
            dependsOn: [{ target: `${verb}--*`, params: 'forward' }],
            inputs: Array.dedupe(['...', ...members.flatMap(([, { inputs = ['default', '^default'] }]) => inputs).map((entry) => (Predicate.hasProperty(entry, 'dependentTasksOutputFiles') ? { ...entry, transitive: true } : entry))]),
        }),
    );
};

const openWorkspace = (module: string, context: CreateNodesContext, name: string, options: unknown, linked: Map<string, (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]>) => {
    const { workspaceRoot } = context;
    const link = (edges: (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]) =>
        Effect.sync(() => {
            linked.set(workspaceRoot, edges);
        });
    const member = buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file))));
    const jsonCache: RawTsconfigJsonCache = new Map();
    const failures: [file: string | null, error: Error][] = [];
    return {
        ...context,
        exec: { npm: 'npx', pnpm: 'pnpm exec', yarn: 'yarn', bun: 'bun' }[detectPackageManager(workspaceRoot)],
        failures,
        platform: PLATFORM,
        holds: (root: string) => existsSync(join(workspaceRoot, root, 'project.json')) || (member(posix.join(root, 'package.json')) && existsSync(join(workspaceRoot, root, 'package.json'))),
        input: (root: string) => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default'),
        caching: <C extends { readonly sources: readonly string[]; readonly installed?: readonly string[] }, X = never>(cache: Omit<Parameters<typeof caching<C, X>>[0], 'name' | 'options'>) => caching<C, X>({ ...cache, name, options }),
        link,
        load: Effect.fnUntraced(function* <S extends Schema.Decoder<unknown>>(file: string, task: unknown, schema: S) {
            const { reply, loaded, imports } = yield* request(
                Effect.sync(() => new Worker(createRequire(module).resolve('#/worker'), { workerData: task })),
                Answered,
                file,
            );
            return { reply: yield* Schema.decodeUnknownEffect(schema)(reply), loaded: Array.dedupe([file, ...loaded.map((at) => normalizePath(relative(workspaceRoot, at)))]).filter(within), imports: imports.filter(([, from]) => inside(workspaceRoot)(from)) };
        }),
        configInputs: Effect.fnUntraced(function* (root: string, loaded: readonly string[], folders: readonly string[] = [root]) {
            const { walkTsconfigExtendsChain } = yield* Effect.promise(() => import('@nx/js/internal'));
            const nearest = Array.getSomes(folders.map((folder) => Array.findFirst(ancestorDirectories(posix.join(folder, 'tsconfig.json')), (at) => Option.liftPredicate(join(workspaceRoot, at, 'tsconfig.json'), existsSync))));
            const extended: string[] = [];
            const visit = (at: string) => {
                extended.push(normalizePath(relative(workspaceRoot, at)));
                return 'continue' as const;
            };
            Array.dedupe(nearest).forEach((config) => walkTsconfigExtendsChain(config, visit, { jsonCache }));
            const outside = (at: string) => posix.dirname(at) !== root;
            return [
                ...loaded.filter(outside).map((at) => posix.join('{workspaceRoot}', at)),
                ...Array.dedupe(extended)
                    .filter((at) => hashable(at) && outside(at))
                    .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
            ];
        }),
        forEach: <A, E, R>(files: readonly string[], infer: (file: string) => Effect.Effect<A, E, R>) =>
            Effect.partition(files, (file) => Effect.mapBoth(Effect.sandbox(infer(file)), { onFailure: (cause) => Cause.prettyErrors(cause).map((error): [string, Error] => [file, error]), onSuccess: (value): readonly [string, A] => [file, value] }), { concurrency: 'unbounded' }).pipe(
                Effect.map(([results, refused]) => {
                    failures.push(...refused.flat());
                    return results;
                }),
            ),
    };
};

const executorModules = ({ workspaceRoot, holds }: Workspace) => {
    const read = new Map<string, readonly string[]>();
    return (executor: string) =>
        read.getOrInsertComputed(executor, () => {
            const [provider, name] = parseExecutor(executor);
            const folder = Option.liftThrowable(readModulePackageJson)(provider, [workspaceRoot]).pipe(
                Option.filter(({ path }) => Predicate.and(within, holds)(normalizePath(relative(workspaceRoot, dirname(path))))),
                Option.flatMapNullishOr(({ path, packageJson }) => UndefinedOr.map(packageJson.executors, (at) => join(dirname(path), at))),
                Option.flatMap((at) => Option.filterMap(Option.fromUndefinedOr(readJsonFile<ExecutorsJson>(at).executors?.[name]), (entry) => (Predicate.isString(entry) ? Result.failVoid : Result.succeed(dirname(join(dirname(at), entry.schema)))))),
            );
            return Option.match(folder, {
                onNone: Array.empty<string>,
                onSome: (root) => {
                    const entries = readdirSync(root, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile());
                    const modules = resolveImports(
                        workspaceRoot,
                        entries.map((entry) => join(entry.parentPath, entry.name)),
                    );
                    return [join(root, '**/*'), ...modules.filter((at) => !inside(root)(at))].map((at) => posix.join('{workspaceRoot}', normalizePath(relative(workspaceRoot, at))));
                },
            });
        });
};

const completeProject =
    ({ exec, nxJsonConfiguration }: Workspace, modulesOf: ReturnType<typeof executorModules>, { name: owner, exports }: PackageJson, provided: Readonly<Record<string, { readonly executor: string; readonly description: string }>>) =>
    ({ targets: stated = {}, release, ...project }: NonNullable<CreateNodesResult['projects']>[string]) => {
        const written = Record.keys(Record.filter(stated, ({ outputs = [] }, name) => name.includes('--') && outputs.length > 0));
        const tools = Array.dedupe(written.map((target) => target.slice(target.indexOf('--') + '--'.length)));
        const [technology = tools[0]] = project.metadata?.technologies ?? [];
        const cleaning = Record.filter(stated, (_, name) => name.startsWith('clean--'));
        const cleaned = Record.map(written.length > 0 && Record.isEmptyRecord(cleaning) ? { [`clean--${Predicate.isTupleOf(tools, 1) ? tools[0] : technology}`]: {} } : cleaning, (row) => mergeTargetConfigurations(row, { options: { ...(written.length > 0 && { targets: written }) } }));
        const rows = Record.filter({ ...stated, ...cleaned }, (_, name) => /--|^nx-/u.test(name));
        const targets = Record.map(rows, (target, name): TargetConfiguration => {
            const owned = target.command === undefined ? provided[target.executor ?? name.replaceAll(/^nx-|--.*$/gu, '')] : undefined;
            const held = owned === undefined ? target : mergeTargetConfigurations({ ...target, executor: owned.executor }, { inputs: target.dependsOn === undefined ? [] : [{ dependentTasksOutputFiles: '**/*' }], metadata: { description: owned.description, help: { command: `${exec} nx run --help`, example: {} } } });
            const modules = UndefinedOr.match(held.executor, { onUndefined: Array.empty<string>, onDefined: modulesOf });
            const inputs = held.inputs === undefined || held.inputs.some(Predicate.hasProperty('externalDependencies')) ? held.inputs : [...held.inputs, { externalDependencies: [] }];
            return {
                ...held,
                ...((inputs !== undefined || modules.length > 0) && { inputs: [...(inputs ?? ['default', '^default']), ...modules] }),
                metadata: { ...(technology !== undefined && { technologies: [technology] }), ...held.metadata },
            };
        });
        const { projects: released = [], groups = {} } = nxJsonConfiguration.release ?? {};
        const releaseTags = Array.dedupe(
            [released, ...Object.values(groups).map(Struct.get('projects'))]
                .flatMap(Array.ensure<string>)
                .filter((selector) => selector.startsWith('tag:'))
                .map((selector) => selector.slice('tag:'.length)),
        );
        const versioned = release !== undefined && Predicate.hasProperty(exports, './release/version-actions') ? { ...release, version: { versionActions: `${owner}/release/version-actions`, ...release.version } } : release;
        return {
            ...project,
            ...(versioned !== undefined && { tags: [...(project.tags ?? []), ...releaseTags], ...(Struct.keys(versioned).length > 0 && { release: versioned }) }),
            targets: Record.union(aggregates(targets), { ...stated, ...targets }, (aggregate, own) => mergeTargetConfigurations(own, aggregate)),
        };
    };

const infer = <S extends Schema.Decoder<unknown>>(module: string, pattern: string, options: S, body: (files: readonly string[], settings: S['Type'], workspace: Workspace) => Effect.fn.Return<CreateNodesResultArray, Error, NodeServices | Scope.Scope>) => {
    const inferProjects = Effect.fnUntraced(body);
    const linked = new Map<string, (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]>();
    const nodes: CreateNodesFunction = (files, raw, context) =>
        run(
            Effect.gen(function* () {
                const [manifest, settings] = yield* Effect.all([Effect.fromNullishOr(findPackageJSON(module)), Schema.decodeEffect(options)(raw ?? {})]);
                const owner = readJsonFile<PackageJson>(manifest);
                const own: Readonly<Record<string, { readonly description: string }>> = owner.executors === undefined ? {} : readJsonFile<typeof collection>(join(dirname(manifest), owner.executors)).executors;
                const provided = Record.fromEntries(
                    [
                        { name: plugin.name, executors: collection.executors },
                        { name: owner.name, executors: own },
                    ].flatMap(({ name, executors }) => Record.collect(executors, (executor, { description }) => [executor, { description, executor: `${name}:${executor}` }] as const)),
                );
                const workspace = openWorkspace(module, context, `${posix.basename(owner.name)}.hash`, settings, linked);
                yield* workspace.link(Array.empty);
                const inputs = yield* inferProjects(files, settings, workspace).pipe(Effect.provideService(Root, context.workspaceRoot));
                const complete = completeProject(workspace, executorModules(workspace), owner, provided);
                const results = inputs.map(([file, { projects = {}, ...result }]): CreateNodesResultArray[number] => [file, { ...result, projects: Record.map(projects, complete) }]);
                return workspace.failures.length === 0 ? results : yield* Effect.fail(new AggregateCreateNodesError(workspace.failures, results));
            }),
        );
    const createDependencies: CreateDependencies = (_, context) => {
        const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
        const named = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
        return Array.getSomes(
            (linked.get(context.workspaceRoot)?.(context) ?? []).map((edge) =>
                Option.map(Option.all({ source: named(edge.source), target: named(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                    edge.type === DependencyType.static && edge.sourceFile !== undefined && findProjectForPath(edge.sourceFile, names) !== source ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                ),
            ),
        );
    };
    return { createNodes: [pattern, nodes] satisfies CreateNodes, createDependencies };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { aggregates, caching, hashable, infer, parsed, PLATFORM, required, Root, type Workspace };
