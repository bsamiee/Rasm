import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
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
import { Array, Cause, Clock, Effect, type FileSystem, identity, MutableRef, Option, Predicate, Record, Result, Schema, type Scope, Struct, UndefinedOr } from 'effect';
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM = { runtime: 'node -p process.platform+process.arch' } as const;

// --- [SERVICES] ------------------------------------------------------------------------

const evaluated = Effect.runSync(Clock.currentTimeMillis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashable = (at: string) => within(at) && at !== getRootTsConfigFileName();

const findManifest = UndefinedOr.liftThrowable(findPackageJSON);

const readImports = (files: readonly string[]) => findImports({ [plugin.name]: [...files] }).flatMap(({ file, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, file] as const));

const resolveImports = (workspaceRoot: string, files: readonly string[], seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const resolutions = readImports(files).map(([specifier, file]) => Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => findManifest(specifier, file) }));
    const [modules, unresolved] = Array.partition(resolutions, identity);
    const contained = (at: string) => isAbsolute(at) && within(relative(workspaceRoot, at));
    const next = Array.dedupe(modules).filter((at) => contained(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathSync(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? resolveImports(workspaceRoot, next, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(contained).map((folder) => join(folder, '**/*')), ...rest];
};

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

const openWorkspace = (module: string, context: CreateNodesContext, { name: owner }: PackageJson, options: unknown, links: Map<string, (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]>) => {
    const { workspaceRoot } = context;
    const link = (edges: (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]) =>
        Effect.sync(() => {
            links.set(workspaceRoot, edges);
        });
    const local = (at: string) => normalizePath(relative(workspaceRoot, at)) || '.';
    const slot = (key: string) => hashObject({ key, options, workspaceRoot });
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
        caching: Effect.fnUntraced(function* <C extends { readonly sources: readonly string[]; readonly installed?: readonly string[] }>({
            name,
            modules,
            extra = () => Effect.succeed([]),
            keep = ({ sources }) => Array.isReadonlyArrayNonEmpty(sources),
        }: {
            readonly name?: string;
            readonly modules: readonly string[];
            readonly extra?: (entry: C) => Effect.Effect<readonly string[], Error, FileSystem.FileSystem>;
            readonly keep?: (entry: C) => boolean;
        }) {
            const files = [import.meta.filename, createRequire(import.meta.url).resolve('#/worker'), ...modules.map((at) => createRequire(module).resolve(at))];
            const code = hashObject(Array.map(files, hashFile));
            const current = yield* Effect.sync(() => files.every((file) => statSync(file).mtimeMs <= evaluated));
            const [stored, environment] = [MutableRef.make(false), getDaemonClientEnvGeneration()];
            const cache = yield* Effect.acquireRelease(
                Effect.sync(() => new PluginCache<readonly { readonly key: string; readonly code: string; readonly stamp: string; readonly entry: C }[]>(join(workspaceDataDirectoryForWorkspace(workspaceRoot), `${[posix.basename(owner), ...Array.fromNullishOr(name)].join('-')}.hash`))),
                (opened) => Effect.sync(() => opened.writeToDisk()).pipe(Effect.when(Effect.sync(() => MutableRef.get(stored) && getDaemonClientEnvGeneration() === environment))),
            );
            const stamp = Effect.fnUntraced(function* (entries: readonly C[]) {
                const globs = entries.map(({ sources }) => [...sources]);
                const hashes = yield* Effect.promise(() => hashMultiGlobWithWorkspaceContext(workspaceRoot, globs));
                const extras = yield* Effect.forEach(entries, extra, { concurrency: 'unbounded' });
                const installed = entries.map(({ installed: manifests = [] }) => Array.zip(manifests, Array.map(manifests, hashFile)));
                return Array.zip(Array.zip(hashes, extras), installed).map((read) => hashObject(read));
            });
            const recallAll = Effect.fnUntraced(function* <F, E, R>(keys: readonly string[], fresh: (missed: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<Readonly<Record<string, Result.Result<C, F>>>, E, R>) {
                const known = keys.flatMap((key) => cache.get(slot(key)) ?? []).filter((row) => current && row.code === code);
                const matched = Array.zip(known, yield* stamp(known.map(Struct.get('entry')))).filter(([row, now]) => row.stamp === now);
                const found = Record.fromEntries(matched.map(([{ key, entry }]) => [key, Result.succeed(entry)]));
                const missed = Array.difference(keys, Record.keys(found));
                const read = Array.isReadonlyArrayNonEmpty(missed) ? yield* fresh(missed) : {};
                const kept = Record.toEntries(Record.getSuccesses(read)).filter(([, entry]) => current && keep(entry));
                Array.zip(kept, yield* stamp(kept.map(([, entry]) => entry))).forEach(([[key, entry], now]) => {
                    cache.set(slot(key), [{ key, code, stamp: now, entry }, ...Array.take(cache.get(slot(key)) ?? [], 1)]);
                    MutableRef.set(stored, true);
                });
                return { ...found, ...read };
            });
            const recall = <E, R>(key: string, fresh: Effect.Effect<C, E, R>) =>
                recallAll([key], () => Effect.map(Effect.result(fresh), (read) => ({ [key]: read }))).pipe(
                    Effect.flatMap((read) => Effect.fromNullishOr(read[key])),
                    Effect.flatMap(Effect.fromResult),
                );
            return { recall, recallAll };
        }),
        link,
        local,
        load: Effect.fnUntraced(function* <S extends Schema.Decoder<{ readonly loaded: readonly string[] }>>(file: string, answer: S, task: object = {}) {
            const worker = Effect.sync(() => new Worker(createRequire(module).resolve('#/worker'), { workerData: { entry: join(workspaceRoot, file), workspaceRoot, ...task } }));
            const config = yield* request(worker, answer, file);
            return { ...config, loaded: Array.dedupe([file, ...config.loaded.map(local)]).filter(within) };
        }),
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
        configInputs: Effect.fnUntraced(function* (root: string, loaded: readonly string[], folders: readonly string[] = [root]) {
            const { walkTsconfigExtendsChain } = yield* Effect.promise(() => import('@nx/js/internal'));
            const nearest = Array.getSomes(folders.map((folder) => Array.findFirst(ancestorDirectories(posix.join(folder, 'tsconfig.json')), (at) => Option.liftPredicate(join(workspaceRoot, at, 'tsconfig.json'), existsSync))));
            const extended: string[] = [];
            const visit = (at: string) => {
                extended.push(local(at));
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

const executorModules = ({ workspaceRoot, holds, local }: Workspace) => {
    const read = new Map<string, readonly string[]>();
    return (executor: string) =>
        read.getOrInsertComputed(executor, () => {
            const [provider, name] = parseExecutor(executor);
            const folder = Option.liftThrowable(readModulePackageJson)(provider, [workspaceRoot]).pipe(
                Option.filter(({ path }) => Predicate.and(within, holds)(local(dirname(path)))),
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
                    return [join(root, '**/*'), ...modules.filter((at) => !inside(root)(at))].map((at) => posix.join('{workspaceRoot}', local(at)));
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
    const links = new Map<string, (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]>();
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
                const workspace = openWorkspace(module, context, owner, settings, links);
                yield* workspace.link(Array.empty);
                const inputs = yield* inferProjects(files, settings, workspace);
                const complete = completeProject(workspace, executorModules(workspace), owner, provided);
                const results = inputs.map(([file, { projects = {}, ...result }]): CreateNodesResultArray[number] => [file, { ...result, projects: Record.map(projects, complete) }]);
                return workspace.failures.length === 0 ? results : yield* Effect.fail(new AggregateCreateNodesError(workspace.failures, results));
            }),
        );
    const createDependencies: CreateDependencies = (_, context) => {
        const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
        const named = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
        return Array.getSomes(
            (links.get(context.workspaceRoot)?.(context) ?? []).map((edge) =>
                Option.map(Option.all({ source: named(edge.source), target: named(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                    edge.type === DependencyType.static && edge.sourceFile !== undefined && findProjectForPath(edge.sourceFile, names) !== source ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                ),
            ),
        );
    };
    return { createNodes: [pattern, nodes] satisfies CreateNodes, createDependencies };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { aggregates, hashable, infer, PLATFORM, type Workspace };
