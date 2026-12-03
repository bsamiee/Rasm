import { existsSync, readdirSync, realpathSync, statSync } from 'node:fs';
import { createRequire, findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { cwd } from 'node:process';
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
    hashArray,
    normalizePath,
    type NxJsonConfiguration,
    type PackageManager,
    type ProjectConfiguration,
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
import { Array, Clock, Context, Effect, Equal, FileSystem, Function, flow, identity, Match, MutableRef, Option, Predicate, Record, Result, Schema, type Scope, Struct, UndefinedOr } from 'effect';
import type { ExecutorsJson } from 'nx/src/config/misc-interfaces';
import { findImports } from 'nx/src/native';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import collection from '#/executors.json' with { type: 'json' };
import { inside, within } from '#/files';
import plugin from '#/package.json' with { type: 'json' };
import { run } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Verbs = Readonly<Record<string, Readonly<Record<string, TargetConfiguration>>>>;
type Anchor = ReturnType<typeof anchored>;
type Workspace = ReturnType<typeof opened>;
interface Read {
    readonly sources: readonly string[];
    readonly installed?: readonly string[];
}
type Pass<C extends Read> = Effect.Success<ReturnType<typeof caching<C>>>;
type Parse = (file: string, text: string) => { readonly module: { readonly staticImports: readonly { readonly moduleRequest: { readonly value: string }; readonly entries: readonly { readonly isType: boolean }[] }[] } };

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLATFORM = { runtime: 'node -p process.platform+process.arch' } as const;
const EXEC: Readonly<Record<PackageManager, string>> = { npm: 'npx', pnpm: 'pnpm exec', yarn: 'yarn', bun: 'bun' };
const executors = <K extends string>(name: string, executed: Readonly<Record<K, unknown>>): Readonly<Record<K, string>> => Record.map(executed, (_, executor) => `${name}:${executor}`);
const EXECUTORS = executors(plugin.name, collection.executors);
const CONFIG = 'tsconfig.json';

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.fromJsonString(Schema.Struct({ name: Schema.String })).annotate({ description: 'The name field of a package.json' });

// --- [SERVICES] ------------------------------------------------------------------------

const Root = Context.Reference<string>('@rasm/nx/Root', { defaultValue: cwd });
const Plugin = Context.Reference<{ readonly name: string; readonly settings: unknown }>('@rasm/nx/Plugin', { defaultValue: () => ({ name: plugin.name, settings: undefined }) });
const evaluated = Effect.runSync(Clock.currentTimeMillis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashable = (at: string) => within(at) && at !== getRootTsConfigFileName();

const joined: { (that: Verbs): (self: Verbs) => Verbs; (self: Verbs, that: Verbs): Verbs } = Function.dual(2, (self: Verbs, that: Verbs): Verbs => Record.union(self, that, (base, stated) => Record.union(base, stated, (held, over) => mergeTargetConfigurations(over, held))));

const templated = (root: string) => (at: string) => (root !== '.' && inside(root)(at) ? posix.join('{projectRoot}', posix.relative(root, at)) : posix.join('{workspaceRoot}', at));

const namedInput = (root: string, context: CreateNodesContext) => ('production' in getNamedInputs(resolve(context.workspaceRoot, root), context) ? 'production' : 'default');

const tagged = ({ release }: NxJsonConfiguration) => Array.dedupe([...Array.ensure(release?.projects ?? []), ...Object.values(release?.groups ?? {}).flatMap(({ projects }) => Array.ensure(projects))].filter((selector) => selector.startsWith('tag:')).map((selector) => selector.slice('tag:'.length)));

const imported = (workspaceRoot: string, files: readonly string[], seen: ReadonlySet<string> = new Set(files)): readonly string[] => {
    const expressions = findImports({ [workspaceRoot]: [...files] }).flatMap(({ file, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => ({ file, specifier })));
    const resolutions = expressions.map(({ file, specifier }) => Result.try({ try: () => createRequire(file).resolve(specifier), catch: () => UndefinedOr.liftThrowable(findPackageJSON)(specifier, file) }));
    const [modules, unresolved] = Array.partition(resolutions, identity);
    const held = (at: string) => isAbsolute(at) && within(relative(workspaceRoot, at));
    const next = Array.dedupe(modules).filter((at) => held(at) && !seen.has(at));
    const packages = unresolved.filter(Predicate.isNotUndefined).map((at) => dirname(realpathSync(at)));
    const rest = Array.isReadonlyArrayNonEmpty(next) ? imported(workspaceRoot, next, seen.union(new Set(next))) : [];
    return [...files, ...packages.filter(held).map((folder) => join(folder, '**/*')), ...rest];
};

const anchored = (workspaceRoot: string) => {
    const member = buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file))));
    const holds = (root: string) => existsSync(join(workspaceRoot, root, 'project.json')) || (member(posix.join(root, 'package.json')) && existsSync(join(workspaceRoot, root, 'package.json')));
    const executions = new Map<string, readonly string[]>();
    const executed = (executor: string) =>
        executions.getOrInsertComputed(executor, () => {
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
                    const modules = imported(
                        workspaceRoot,
                        entries.map((entry) => join(entry.parentPath, entry.name)),
                    );
                    return [join(root, '**/*'), ...modules.filter((at) => !inside(root)(at))].map((at) => posix.join('{workspaceRoot}', normalizePath(relative(workspaceRoot, at))));
                },
            });
        });
    return { workspaceRoot, exec: EXEC[detectPackageManager(workspaceRoot)], holds, executed, configs: new Map() satisfies RawTsconfigJsonCache } as const;
};

const extended = Effect.fnUntraced(function* ({ workspaceRoot, configs }: Anchor, root: string, folders: readonly string[] = [root]) {
    const { walkTsconfigExtendsChain } = yield* Effect.promise(() => import('@nx/js/internal'));
    const files: string[] = [];
    const nearest = (folder: string) => Array.findFirst(ancestorDirectories(posix.join(folder, CONFIG)), (at) => Option.liftPredicate(join(workspaceRoot, at, CONFIG), existsSync));
    Array.dedupe(Array.getSomes(folders.map(nearest))).forEach((config) =>
        walkTsconfigExtendsChain(
            config,
            (at) => {
                files.push(at);
                return 'continue';
            },
            { jsonCache: configs },
        ),
    );
    return Array.dedupe(files.map((at) => normalizePath(relative(workspaceRoot, at))))
        .filter((at) => hashable(at) && posix.dirname(at) !== root)
        .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] }));
});

const caching = Effect.fnUntraced(function* <C extends Read, X = never>({
    name,
    modules,
    options,
    extra = () => Effect.succeed([]),
    steady = getDaemonClientEnvGeneration,
    keep = ({ sources, installed = [] }) => sources.length + installed.length > 0,
    depth = 2,
}: {
    readonly name?: string;
    readonly modules: readonly string[];
    readonly options?: unknown;
    readonly extra?: (entry: C, root: string) => Effect.Effect<readonly string[], X>;
    readonly steady?: () => unknown;
    readonly keep?: (entry: C) => boolean;
    readonly depth?: number;
}) {
    const [root, owner] = yield* Effect.all([Root, Plugin]);
    const files = [import.meta.filename, ...modules.map((module) => fileURLToPath(module))];
    const digest = hashArray([...files.flatMap((file) => Array.fromNullishOr(hashFile(file))), hashObject({ options: options ?? owner.settings })]);
    const current = yield* Effect.sync(() => files.every((file) => statSync(file).mtimeMs <= evaluated));
    const [stored, reading] = [MutableRef.make(false), steady()];
    const cache = yield* Effect.acquireRelease(
        Effect.sync(() => new PluginCache<readonly (C & { readonly stamp: string })[]>(join(workspaceDataDirectoryForWorkspace(root), name ?? `${posix.basename(owner.name)}.hash`))),
        (opened) => Effect.sync(() => opened.writeToDisk()).pipe(Effect.when(Effect.sync(() => MutableRef.get(stored) && steady() === reading))),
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
                    cache.set(slot(key), [entry, ...Array.take(cache.get(slot(key)) ?? [], depth - 1)]);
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

const inferring = <S extends Schema.Decoder<unknown>, A, R>(options: S, entered: <B, E>(effect: Effect.Effect<B, E, R>) => Promise<B>, body: (files: readonly string[], settings: S['Type'], context: CreateNodesContext) => Effect.fn.Return<A, Error, NoInfer<R>>) => {
    const inferred = Effect.fnUntraced(body);
    return (files: readonly string[], raw: unknown, context: CreateNodesContext) => entered(Effect.flatMap(Schema.decodeEffect(options)(raw ?? {}), (settings) => inferred(files, settings, context)).pipe(Effect.provideService(Root, context.workspaceRoot)));
};

const inferringFiles = <S extends Schema.Decoder<unknown>, C extends Read, R>(
    options: S,
    entered: <B, E>(effect: Effect.Effect<B, E, R | Scope.Scope>) => Promise<B>,
    cache: Omit<Parameters<typeof caching<C>>[0], 'options'>,
    select: (files: readonly string[], anchor: Anchor) => Effect.Effect<readonly string[]>,
    infer: (file: string, pass: Pass<C>, settings: S['Type'], context: CreateNodesContext, anchor: Anchor, selected: readonly string[]) => Effect.Effect<CreateNodesResult, Error, R | Scope.Scope>,
) =>
    inferring(options, entered, function* (files, settings, context) {
        const anchor = anchored(context.workspaceRoot);
        const [pass, selected] = yield* Effect.all([caching<C>({ ...cache, options: settings }), select(files, anchor)]);
        return yield* Effect.promise(() => createNodesFromFiles((file) => entered(Effect.provideService(infer(file, pass, settings, context, anchor, selected), Root, context.workspaceRoot)), selected, settings, context));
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
    const read = yield* Effect.forEach(Array.dedupe(manifests), (at) => Effect.map(Effect.flatMap(fs.readFileString(at), Schema.decodeEffect(Named)), ({ name }) => (at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail({ name, folder: dirname(at) }))), { concurrency: 'unbounded' });
    const [packages, linked] = Array.partition(read, identity);
    return { packages: Array.dedupe(packages), linked: Array.dedupe(linked.map(({ name }) => name)), folders: linked.map(({ folder }) => folder), installed };
});

const filled = (verbs: Verbs, technology: string, exec: string): Verbs => {
    const written = Record.collect(verbs, (verb, tools) => Record.keys(Record.filter(tools, ({ outputs = [] }) => outputs.length > 0)).map((tool) => ({ tool, name: `${verb}--${tool}` }))).flat();
    const removed = written.map(Struct.get('name'));
    const owners = Array.dedupe(written.map(Struct.get('tool')));
    const stated = verbs['clean'] ?? {};
    const rows = Record.isEmptyRecord(stated) && Array.isReadonlyArrayNonEmpty(removed) ? { [Predicate.isTupleOf(owners, 1) ? owners[0] : technology]: {} } : stated;
    return {
        ...verbs,
        clean: Record.map(rows, (row: TargetConfiguration<Readonly<Record<string, unknown>>>) => ({
            executor: EXECUTORS.clean,
            inputs: [{ externalDependencies: [] }],
            ...row,
            options: { ...(Array.isReadonlyArrayNonEmpty(removed) && { targets: removed }), ...row.options },
            metadata: { description: 'Removes the outputs of the targets its options name', help: { command: `${exec} nx run --help`, example: {} }, ...row.metadata },
        })),
        attach: Record.map(verbs['attach'] ?? {}, (row) => ({
            executor: EXECUTORS.attach,
            inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }],
            ...row,
            metadata: { description: "Uploads the files its dependencies wrote to the GitHub release of the project's tag at the checked-out commit", help: { command: 'gh release upload --help', example: { options: { dryRun: true } } }, ...row.metadata },
        })),
    };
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

const aggregated = (verbs: Verbs, technology: string, anchor: Anchor, own: Readonly<Record<string, TargetConfiguration>> = {}): Record<string, TargetConfiguration> => {
    const provided = (target: TargetConfiguration): TargetConfiguration => {
        const modules = UndefinedOr.match(target.executor, { onUndefined: Array.empty<string>, onDefined: anchor.executed });
        return Array.isReadonlyArrayNonEmpty(modules) ? { ...target, inputs: [...(target.inputs ?? ['default', '^default']), ...modules] } : target;
    };
    const targets = Record.fromEntries(Record.collect(filled(verbs, technology, anchor.exec), (verb, tools) => Record.collect(tools, (tool, target): [string, TargetConfiguration] => [`${verb}--${tool}`, { ...provided(target), metadata: { technologies: [technology], ...target.metadata } }])).flat());
    return { ...aggregates(targets), ...targets, ...Record.map(own, provided) };
};

const projected = (root: string, technology: string, verbs: Verbs, anchor: Anchor, extra: Partial<ProjectConfiguration> = {}) => ({ root, metadata: { technologies: [technology] }, ...extra, targets: aggregated(verbs, technology, anchor) }) satisfies ProjectConfiguration;

const opened = (context: CreateNodesContext) => {
    const anchor = anchored(context.workspaceRoot);
    const linked: ((context: CreateDependenciesContext) => readonly RawProjectGraphDependency[])[] = [];
    const failures: [file: string | null, error: Error][] = [];
    return {
        ...context,
        ...Struct.pick(anchor, ['exec', 'holds', 'executed']),
        failures,
        linked,
        platform: PLATFORM,
        input: (root: string) => namedInput(root, context),
        link: (edges: (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]) =>
            Effect.sync(() => {
                linked.push(edges);
            }),
        compilerOptions: (root: string, folders?: readonly string[]) => extended(anchor, root, folders),
        forEach: <A, E extends Error, R>(files: readonly string[], infer: (file: string) => Effect.Effect<A, E, R>) =>
            Effect.partition(files, (file) => Effect.mapBoth(infer(file), { onFailure: (error): [string, Error] => [file, error], onSuccess: (value): readonly [string, A] => [file, value] }), { concurrency: 'unbounded' }).pipe(
                Effect.map(([results, refused]) => {
                    failures.push(...refused);
                    return results;
                }),
            ),
    };
};

const completed =
    (workspace: Workspace, { name: owner, exports }: PackageJson, collections: Readonly<Record<string, { readonly executor: string; readonly description: string }>>) =>
    ({ targets: stated = {}, release, ...project }: NonNullable<CreateNodesResult['projects']>[string]) => {
        const written = Record.keys(Record.filter(stated, ({ outputs = [] }) => outputs.length > 0));
        const tools = Array.dedupe(written.map((target) => target.slice(target.indexOf('--') + '--'.length)));
        const [technology = tools[0]] = project.metadata?.technologies ?? [];
        const derived: Record<string, TargetConfiguration> = written.length === 0 || Record.keys(stated).some((target) => target.startsWith('clean--')) ? {} : { [`clean--${Predicate.isTupleOf(tools, 1) ? tools[0] : technology}`]: {} };
        const rows = Record.filter({ ...stated, ...derived }, ({ executor }, name) => executor !== undefined || /--|^nx-/u.test(name));
        const targets = Record.map(rows, (target, name): TargetConfiguration => {
            const verb = name.replaceAll(/^nx-|--.*$/gu, '');
            const { executor = target.command === undefined ? verb : undefined } = target;
            const owned = executor === undefined ? undefined : collections[executor];
            const row = Match.value(verb).pipe(
                Match.when('clean', (): TargetConfiguration => ({ inputs: [], options: { ...(written.length > 0 && { targets: written }) } })),
                Match.whenOr('attach', 'release-publish', (): TargetConfiguration => ({ inputs: [{ dependentTasksOutputFiles: '**/*' }] })),
                Match.orElse((): TargetConfiguration => ({})),
            );
            const held = mergeTargetConfigurations({ ...target, ...(owned !== undefined && { executor: owned.executor }) }, { ...row, ...(owned !== undefined && { executor: owned.executor, metadata: { description: owned.description, help: { command: `${workspace.exec} nx run --help`, example: {} } } }) });
            const modules = UndefinedOr.match(held.executor, { onUndefined: Array.empty<string>, onDefined: workspace.executed });
            const inputs = held.inputs === undefined || held.inputs.some(Predicate.hasProperty('externalDependencies')) ? held.inputs : [...held.inputs, { externalDependencies: [] }];
            return {
                ...held,
                ...((inputs !== undefined || modules.length > 0) && { inputs: [...(inputs ?? ['default', '^default']), ...modules] }),
                metadata: { ...(technology !== undefined && { technologies: [technology] }), ...held.metadata },
            };
        });
        return {
            ...project,
            ...(release !== undefined && {
                tags: [...(project.tags ?? []), ...tagged(workspace.nxJsonConfiguration)],
                release: Predicate.hasProperty(exports, './release/version-actions') ? { ...release, version: { versionActions: `${owner}/release/version-actions`, ...release.version } } : release,
            }),
            targets: { ...aggregates(targets), ...stated, ...targets },
        };
    };

const infer = <S extends Schema.Decoder<unknown>>(module: string, pattern: string, options: S, body: (files: readonly string[], settings: S['Type'], workspace: Workspace) => Effect.fn.Return<CreateNodesResultArray, Error, NodeServices | Scope.Scope>) => {
    const inferred = Effect.fnUntraced(body);
    const passes = new Map<string, Workspace['linked']>();
    const nodes: CreateNodesFunction = (files, raw, context) =>
        run(
            Effect.gen(function* () {
                const [manifest, settings] = yield* Effect.all([Effect.fromNullishOr(findPackageJSON(module)), Schema.decodeEffect(options)(raw ?? {})]);
                const [workspace, owner] = [opened(context), readJsonFile<PackageJson>(manifest)];
                passes.set(context.workspaceRoot, workspace.linked);
                const own: Readonly<Record<string, { readonly description: string }>> = owner.executors === undefined ? {} : readJsonFile<typeof collection>(join(dirname(manifest), owner.executors)).executors;
                const collections = Record.fromEntries(
                    [[plugin.name, collection.executors] as const, [owner.name, own] as const].flatMap(([name, entries]) => Record.collect(entries, (executor, { description }): [string, { readonly executor: string; readonly description: string }] => [executor, { executor: `${name}:${executor}`, description }])),
                );
                const inputs = yield* inferred(files, settings, workspace).pipe(Effect.provideService(Root, context.workspaceRoot), Effect.provideService(Plugin, { name: owner.name, settings }));
                const results = inputs.map(([file, { projects = {}, ...result }]): CreateNodesResultArray[number] => [file, { ...result, projects: Record.map(projects, completed(workspace, owner, collections)) }]);
                return workspace.failures.length === 0 ? results : yield* Effect.fail(new AggregateCreateNodesError(workspace.failures, results));
            }),
        );
    const createDependencies: CreateDependencies = (_, context) => {
        const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
        const named = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in context.projects || id in (context.externalNodes ?? {})));
        return Array.getSomes(
            (passes.get(context.workspaceRoot) ?? [])
                .flatMap((edges) => edges(context))
                .map((edge) =>
                    Option.map(Option.all({ source: named(edge.source), target: named(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                        edge.type === DependencyType.static && edge.sourceFile !== undefined && findProjectForPath(edge.sourceFile, names) !== source ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                    ),
                ),
        );
    };
    return { createNodes: [pattern, nodes] satisfies CreateNodes, createDependencies };
};

const linking = () => {
    const held = new Map<string, (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]>();
    const createDependencies: CreateDependencies = (_, context) => {
        const names = createProjectRootMappingsFromProjectConfigurations(context.projects);
        const named = (at: string) => Option.orElse(Option.fromUndefinedOr(names.get(at)), () => Option.liftPredicate(at, (id) => id in (context.externalNodes ?? {})));
        return Array.getSomes(
            (held.get(context.workspaceRoot)?.(context) ?? []).map((edge) =>
                Option.map(Option.all({ source: named(edge.source), target: named(edge.target) }), ({ source, target }): RawProjectGraphDependency =>
                    edge.type === DependencyType.static && edge.sourceFile !== undefined && findProjectForPath(edge.sourceFile, names) !== source ? { source, target, type: DependencyType.implicit } : { ...edge, source, target },
                ),
            ),
        );
    };
    return {
        link: (workspaceRoot: string, edges: (context: CreateDependenciesContext) => readonly RawProjectGraphDependency[]) =>
            Effect.sync(() => {
                held.set(workspaceRoot, edges);
            }),
        createDependencies,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { aggregated, aggregates, type Anchor, anchored, caching, EXECUTORS, executors, extended, hashable, infer, inferring, inferringFiles, joined, linking, Named, namedInput, parsed, type Pass, PLATFORM, projected, required, Root, tagged, templated, type Verbs, type Workspace };
