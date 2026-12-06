import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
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
    normalizePath,
    type PostTasksExecution,
    type PreTasksExecution,
    type RawProjectGraphDependency,
    readJsonFile,
    type TargetConfiguration,
} from '@nx/devkit';
import {
    buildPackageJsonPatterns,
    buildPackageJsonWorkspacesMatcher,
    createProjectRootMappingsFromProjectConfigurations,
    getDaemonClientEnvGeneration,
    getNamedInputs,
    hashFile,
    hashObject,
    mergeTargetConfigurations,
    type PackageJson,
    PluginCache,
    parseExecutor,
    quoteShellArg,
    readModulePackageJson,
} from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Cause, Clock, Effect, type FileSystem, flow, identity, MutableRef, Option, Predicate, Record, Result, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { findImports } from 'nx/src/native';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import { run } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Workspace = ReturnType<typeof openWorkspace>['workspace'];
type Entry = Readonly<Record<'sources', readonly string[]> & Partial<Record<'installed' | 'warnings', readonly string[]> & Record<'failures', readonly [file: string, error: Error][]>>>;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.StructWithRest(Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)]);

// --- [SERVICES] ------------------------------------------------------------------------

const loadTime = Effect.runSync(Clock.currentTimeMillis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const isWorkspacePath = (at: string) => isContainedRelativePath(at) && !normalizePath(at).split('/').includes('node_modules');

const readImports = (files: readonly string[]) => findImports({ [plugin.name]: [...files] }).flatMap(({ file, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const));

const resolveImports = (workspaceRoot: string, files: readonly string[], seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const resolutions = readImports(files).map(([specifier, file]) => Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => findManifest(specifier, file) }));
    const [modules, unresolved] = Array.partition(resolutions, identity);
    const contained = (at: string) => isAbsolute(at) && isWorkspacePath(relative(workspaceRoot, at));
    const next = Array.dedupe(modules).filter((at) => contained(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathSync(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? resolveImports(workspaceRoot, next, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(contained).map((folder) => join(folder, '**/*')), ...rest];
};

const aggregates = (targets: Readonly<Record<string, TargetConfiguration>>): Record<string, TargetConfiguration> => {
    const rows = Record.toEntries(targets).filter(([name]) => name.includes('--'));
    const groups = Array.groupBy(rows, ([name]) => name.slice(0, name.indexOf('--')));
    return Record.filterMap(groups, (members, verb) => {
        const selective = verb === 'test' || verb === 'bench';
        const included = selective ? members.filter(([, { metadata }]) => metadata?.['standalone'] !== true) : members;
        return Array.isReadonlyArrayNonEmpty(included)
            ? Result.succeed<TargetConfiguration>({
                  dependsOn: selective ? ['...', ...included.map(([target]) => ({ target, params: 'forward' as const }))] : [{ target: `${verb}--*`, params: 'forward' }],
                  inputs: Array.dedupe(['...', ...included.flatMap(([, { inputs = ['default', '^default'] }]) => inputs).map((entry) => (Predicate.hasProperty(entry, 'dependentTasksOutputFiles') ? { ...entry, transitive: true } : entry))]),
              })
            : Result.failVoid;
    });
};

const openCache = Effect.fnUntraced(function* (module: string, worker: readonly string[], workspaceRoot: string, owner: PackageJson) {
    const [stored, environment] = [MutableRef.make(false), getDaemonClientEnvGeneration()];
    const cache = yield* Effect.acquireRelease(
        Effect.sync(() => new PluginCache<readonly { readonly key: string; readonly code: string; readonly stamp: string; readonly entry: unknown }[]>(join(workspaceDataDirectoryForWorkspace(workspaceRoot), `${posix.basename(owner.name)}.hash`))),
        (opened) => Effect.sync(() => opened.writeToDisk()).pipe(Effect.when(Effect.sync(() => MutableRef.get(stored) && getDaemonClientEnvGeneration() === environment))),
    );
    const readCode = yield* Effect.cached(
        Effect.sync(() => {
            const files = resolveImports(workspaceRoot, [fileURLToPath(module), fileURLToPath(import.meta.resolve('#/worker')), ...worker]);
            return { code: hashObject([owner.version, plugin.version, ...Array.map(files, hashFile)]), current: files.every((file) => statSync(file).mtimeMs <= loadTime) };
        }),
    );
    return { cache, stored, readCode };
});

const openWorkspace = (context: CreateNodesContext, options: typeof Options.Type, worker: readonly string[], { cache, stored, readCode }: Effect.Success<ReturnType<typeof openCache>>, links: Map<string, (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]>) => {
    const { workspaceRoot } = context;
    const failures: [file: string | null, error: Error][] = [];
    const relativize = (at: string) => normalizePath(relative(workspaceRoot, at)) || '.';
    const hashKey = (key: string) => hashObject({ key, options, workspaceRoot });
    const member = buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file))));
    const jsonCache: RawTsconfigJsonCache = new Map();
    const input = (root: string) => ('production' in getNamedInputs(resolve(workspaceRoot, root), context) ? 'production' : 'default');
    const memoizeAll = Effect.fnUntraced(function* <C extends Entry, F, E, R>(
        keys: readonly string[],
        fresh: (missed: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<Readonly<Record<string, Result.Result<C, F>>>, E, R>,
        extra: (entry: C) => Effect.Effect<readonly string[], Error, FileSystem.FileSystem> = () => Effect.succeed([]),
    ) {
        const { code, current } = yield* readCode;
        const stamp = Effect.fnUntraced(function* (entries: readonly C[]) {
            const globs = entries.map(({ sources }) => [...sources]);
            const hashes = yield* Effect.promise(() => hashMultiGlobWithWorkspaceContext(workspaceRoot, globs));
            const extras = yield* Effect.forEach(entries, extra, { concurrency: 'unbounded' });
            const installed = entries.map(({ installed: manifests = [] }) => Array.zip(manifests, Array.map(manifests, hashFile)));
            return Array.zip(Array.zip(hashes, extras), installed).map((read) => hashObject(read));
        });
        const known = keys.flatMap((key) => cache.get(hashKey(key)) ?? []).filter((row): row is typeof row & { readonly entry: C } => current && row.code === code);
        const matched = Array.zip(known, yield* stamp(known.map(Struct.get('entry')))).filter(([row, now]) => row.stamp === now);
        const found = Record.fromEntries(matched.map(([{ key, entry }]) => [key, Result.succeed(entry)]));
        const missed = Array.difference(keys, Record.keys(found));
        const read = Array.isReadonlyArrayNonEmpty(missed) ? yield* fresh(missed) : {};
        const entries = Record.toEntries(Record.getSuccesses(read));
        failures.push(...entries.flatMap(([, entry]) => entry.failures ?? []));
        const kept = entries.filter(([, entry]) => current && Array.isReadonlyArrayNonEmpty(entry.sources) && Array.isReadonlyArrayEmpty(entry.failures ?? []));
        Array.zip(kept, yield* stamp(kept.map(([, entry]) => entry))).forEach(([[key, entry], now]) => {
            cache.set(hashKey(key), [{ key, code, stamp: now, entry }, ...Array.take(cache.get(hashKey(key)) ?? [], 1)]);
            MutableRef.set(stored, true);
        });
        const results = { ...found, ...read };
        yield* Effect.forEach(
            Object.values(Record.getSuccesses(results)).flatMap(({ warnings = [] }) => warnings),
            (warning) => Effect.logWarning(warning),
            { discard: true },
        );
        return results;
    });
    const workspace = {
        ...context,
        options,
        exec: { npm: 'npx', pnpm: 'pnpm exec', yarn: 'yarn', bun: 'bun' }[detectPackageManager(workspaceRoot)],
        isProject: (root: string) => existsSync(join(workspaceRoot, root, 'project.json')) || (member(posix.join(root, 'package.json')) && existsSync(join(workspaceRoot, root, 'package.json'))),
        input,
        memoizeAll,
        memoize: <C extends Entry, E, R>(key: string, fresh: Effect.Effect<C, E, R>, extra?: (entry: C) => Effect.Effect<readonly string[], Error, FileSystem.FileSystem>) =>
            memoizeAll([key], () => Effect.result(fresh).pipe(Effect.map((read) => ({ [key]: read }))), extra).pipe(
                Effect.flatMap((read) => Effect.fromNullishOr(read[key])),
                Effect.flatMap(Effect.fromResult),
            ),
        relativize,
        link: (edges: (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]) =>
            Effect.sync(() => {
                links.set(workspaceRoot, edges);
            }),
        load: Effect.fnUntraced(function* <F extends (task: never, edges: never) => Effect.Effect<object, Error>>(file: string, task: Omit<Parameters<F>[0], 'entry' | 'workspaceRoot'>) {
            const started = Effect.fromNullishOr(worker[0]).pipe(Effect.map((module) => new Worker(new URL(import.meta.resolve('#/worker')), { workerData: { module, task: { entry: join(workspaceRoot, file), workspaceRoot, ...task } } })));
            const peer = yield* Effect.acquireDisposable(started);
            const reply = yield* Effect.callback<Effect.Success<ReturnType<F>> & { readonly loaded: readonly string[] }, Error>((resume) => {
                const end = (cause: unknown) => resume(Effect.fail(new Cause.UnknownError(cause, `${file}: its worker ends before it answers`)));
                peer.once('message', flow(Effect.succeed, resume)).once('error', end).once('exit', end);
            });
            return { ...reply, loaded: Array.dedupe([file, ...reply.loaded.map(relativize)]).filter(isWorkspacePath) };
        }, Effect.scoped),
        findPackages: (file: string, specifiers: readonly string[], files: readonly string[] = []) => {
            const entry = join(workspaceRoot, file);
            const imports = [...specifiers.map((specifier) => [specifier, entry] as const), ...readImports(files.map((at) => join(workspaceRoot, at)))];
            const found = imports.filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(findManifest(specifier, from)));
            const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
            const [packages, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
                const { name } = readJsonFile<PackageJson>(at);
                return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
            });
            return { installed, packages: Array.dedupe(packages), projects: Array.dedupe(projects) };
        },
        configInputs: Effect.fnUntraced(function* (root: string, { loaded, packages, folders = [root] }: Readonly<Record<'loaded' | 'packages', readonly string[]> & Partial<Record<'folders', readonly string[]>>>) {
            const { walkTsconfigExtendsChain } = yield* Effect.promise(() => import('@nx/js/internal'));
            const nearest = Array.getSomes(folders.filter(isWorkspacePath).map((folder) => Array.findFirst(ancestorDirectories(posix.join(folder, 'tsconfig.json')), (at) => Option.liftPredicate(join(workspaceRoot, at, 'tsconfig.json'), existsSync))));
            const extended: string[] = [];
            const visit = (at: string) => {
                extended.push(relativize(at));
                return 'continue' as const;
            };
            Array.dedupe(nearest).forEach((config) => walkTsconfigExtendsChain(config, visit, { jsonCache }));
            const outside = (at: string) => isWorkspacePath(at) && posix.dirname(at) !== root;
            return [
                `^${input(root)}`,
                ...loaded.filter(outside).map((at) => posix.join('{workspaceRoot}', at)),
                ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(getRootTsConfigFileName()))
                    .filter(outside)
                    .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
                { dependentTasksOutputFiles: '**/*', transitive: true },
                { externalDependencies: [...packages] },
            ];
        }),
        forEach: <A, E, R>(files: readonly string[], infer: (file: string) => Effect.Effect<A, E, R>) =>
            Effect.partition(files, (file) => infer(file).pipe(Effect.sandbox, Effect.mapBoth({ onFailure: (cause) => Cause.prettyErrors(cause).map((error): [string, Error] => [file, error]), onSuccess: (value): readonly [string, A] => [file, value] })), { concurrency: 'unbounded' }).pipe(
                Effect.map(([results, refused]) => {
                    failures.push(...refused.flat());
                    return results;
                }),
            ),
    };
    return { failures, workspace };
};

const findExecutorModules = ({ workspaceRoot, isProject, relativize }: Workspace) => {
    const read = new Map<string, readonly string[]>();
    return (executor: string) =>
        read.getOrInsertComputed(executor, () => {
            const [provider, name] = parseExecutor(executor);
            const folder = Option.liftThrowable(readModulePackageJson)(provider, [workspaceRoot]).pipe(
                Option.filter(({ path }) => Predicate.and(isWorkspacePath, isProject)(relativize(dirname(path)))),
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
                    return [join(root, '**/*'), ...modules.filter((at) => !isContainedRelativePath(relative(root, at)))].map((at) => posix.join('{workspaceRoot}', relativize(at)));
                },
            });
        });
};

const quoteCommand = (command: unknown): unknown => {
    const words = Array.isArray(command) && command.every(Predicate.isString) ? command.map(quoteShellArg).join(' ') : command;
    return Predicate.hasProperty(words, 'command') ? Struct.evolve(words, { command: quoteCommand }) : words;
};

const quoteCommands = Struct.evolve({ command: quoteCommand, commands: Array.map(quoteCommand) });

const completeProject =
    ({ exec, nxJsonConfiguration }: Workspace, findModules: ReturnType<typeof findExecutorModules>, { name: owner, exports }: PackageJson, executors: Readonly<Record<string, { readonly executor: string; readonly description: string }>>) =>
    ({ targets: declared = {}, release, ...project }: NonNullable<CreateNodesResult['projects']>[string]) => {
        const packs = Record.keys(declared).filter((name) => release !== undefined && name.startsWith('pack--'));
        const attached: typeof declared = packs.length > 0 ? { 'attach--gh': { dependsOn: packs, ...declared['attach--gh'] } } : {};
        const inferred = Record.map({ ...declared, ...attached }, (target): TargetConfiguration => {
            const listed = [target.options, ...Record.values<string, unknown>(target.configurations ?? {})].flatMap((held: unknown) => (Predicate.hasProperty(held, 'outputs') && Array.isArray(held.outputs) ? held.outputs.map((_, index) => `{options.outputs.${index}}`) : []));
            return { ...(listed.length > 0 && { outputs: Array.dedupe(listed) }), ...target };
        });
        const writers = Record.keys(Record.filter(inferred, ({ outputs = [] }, name) => name.includes('--') && outputs.length > 0));
        const tools = Array.dedupe(writers.map((target) => target.slice(target.indexOf('--') + '--'.length)));
        const [technology = tools[0]] = project.metadata?.technologies ?? [];
        const cleaners = Record.filter(inferred, (_, name) => name.startsWith('clean--'));
        const cleans = Record.map(writers.length > 0 && Record.isEmptyRecord(cleaners) ? { [`clean--${Predicate.isTupleOf(tools, 1) ? tools[0] : technology}`]: {} } : cleaners, (row) => mergeTargetConfigurations(row, { options: { ...(writers.length > 0 && { targets: writers }) } }));
        const rows = Record.filter({ ...inferred, ...cleans }, (_, name) => /--|^nx-/u.test(name));
        const targets = Record.map(rows, (target, name): TargetConfiguration => {
            const own = target.command === undefined ? executors[target.executor ?? name.replaceAll(/^nx-|--.*$/gu, '')] : undefined;
            const row = own === undefined ? target : mergeTargetConfigurations({ ...target, executor: own.executor }, { inputs: target.dependsOn === undefined ? [] : [{ dependentTasksOutputFiles: '**/*' }], metadata: { description: own.description, help: { command: `${exec} nx run --help`, example: {} } } });
            const modules = UndefinedOr.match(row.executor, { onUndefined: Array.empty<string>, onDefined: findModules });
            const inputs = row.inputs === undefined || (row.executor ?? row.command) === undefined || row.inputs.some(Predicate.hasProperty('externalDependencies')) ? row.inputs : [...row.inputs, { externalDependencies: [] }];
            return {
                ...(row.executor === 'nx:run-commands' ? Struct.evolve(row, { options: quoteCommands, configurations: (stated = {}) => Record.map(stated, quoteCommands) }) : row),
                ...(name.startsWith('nx-') && { dependsOn: [...(row.dependsOn ?? []), `^${name}`] }),
                ...((inputs !== undefined || modules.length > 0) && { inputs: [...(inputs ?? ['default', '^default']), ...modules] }),
                metadata: { ...(technology !== undefined && { technologies: [technology] }), ...row.metadata },
            };
        });
        const { projects: released = [], groups = {} } = nxJsonConfiguration.release ?? {};
        const tags = Array.dedupe(
            [released, ...Record.values(groups).map(Struct.get('projects'))]
                .flatMap(Array.ensure<string>)
                .filter((selector) => selector.startsWith('tag:'))
                .map((selector) => selector.slice('tag:'.length)),
        );
        const versioned = release !== undefined && Predicate.hasProperty(exports, './release/version-actions') ? { ...release, version: { versionActions: `${owner}/release/version-actions`, ...release.version } } : release;
        return {
            ...project,
            namedInputs: { platform: [{ runtime: 'node -p process.platform+process.arch' }], ...project.namedInputs },
            ...(versioned !== undefined && { tags: [...(project.tags ?? []), ...tags], ...(Struct.keys(versioned).length > 0 && { release: versioned }) }),
            targets: Record.union(aggregates(targets), { ...inferred, ...targets }, (aggregate, own) => mergeTargetConfigurations(own, aggregate)),
        };
    };

const infer = (
    module: string,
    pattern: string,
    body: (files: readonly string[], workspace: Workspace) => Effect.fn.Return<CreateNodesResultArray, Error, NodeServices | Scope.Scope>,
    { before, after }: { readonly before?: (...call: Parameters<PreTasksExecution>) => Effect.Effect<void, Error, NodeServices | Scope.Scope>; readonly after?: (...call: Parameters<PostTasksExecution>) => Effect.Effect<void, Error, NodeServices | Scope.Scope> } = {},
) => {
    const inferProjects = Effect.fnUntraced(body);
    const worker = Array.fromNullishOr(UndefinedOr.liftThrowable(createRequire(module).resolve)('#/worker'));
    const links: Parameters<typeof openWorkspace>[4] = new Map();
    const nodes: CreateNodesFunction = (files, raw, context) =>
        run(
            Effect.gen(function* () {
                const [manifest, options] = yield* Effect.all([Effect.fromNullishOr(findPackageJSON(module)), Schema.decodeUnknownEffect(Options)(raw ?? {})]);
                const owner = readJsonFile<PackageJson>(manifest);
                const own: Readonly<Record<string, { readonly description: string }>> = owner.executors === undefined ? {} : readJsonFile<typeof collection>(join(dirname(manifest), owner.executors)).executors;
                const executors = Record.map({ ...collection.executors, ...own }, ({ description }, name) => ({ description, executor: `${name in own ? owner.name : plugin.name}:${name}` }));
                const { failures, workspace } = openWorkspace(context, options, worker, yield* openCache(module, worker, context.workspaceRoot, owner), links);
                yield* workspace.link(Array.empty);
                const inputs = yield* inferProjects(files, workspace);
                const complete = completeProject(workspace, findExecutorModules(workspace), owner, executors);
                const results = inputs.map(([file, { projects = {}, ...result }]): CreateNodesResultArray[number] => [file, { ...result, projects: Record.map(projects, complete) }]);
                return failures.length === 0 ? results : yield* Effect.fail(new AggregateCreateNodesError(failures, results));
            }),
        );
    const createDependencies: CreateDependencies = (_, context) => {
        const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
        const findNode = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
        return Array.getSomes(
            (links.get(context.workspaceRoot)?.(context) ?? []).map((edge) =>
                Option.map(Option.all({ source: findNode(edge.source), target: findNode(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                    edge.type === DependencyType.static && edge.sourceFile !== undefined && context.fileMap.projectFileMap[source]?.some(({ file }) => file === edge.sourceFile) !== true ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                ),
            ),
        );
    };
    const preTasksExecution: PreTasksExecution = (...call) => run(before?.(...call) ?? Effect.void);
    const postTasksExecution: PostTasksExecution = (...call) => run(after?.(...call) ?? Effect.void);
    return { createNodes: [pattern, nodes] satisfies CreateNodes, createDependencies, preTasksExecution, postTasksExecution };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { infer, type Workspace };
