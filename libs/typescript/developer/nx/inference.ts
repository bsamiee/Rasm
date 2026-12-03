import { existsSync, statSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, isAbsolute, join, posix, relative, resolve, sep } from 'node:path';
import { cwd } from 'node:process';
import { layer as pathLayer } from '@effect/platform-node/NodePath';
import {
    AggregateCreateNodesError,
    type CreateDependencies,
    type CreateDependenciesContext,
    type CreateNodesContext,
    type CreateNodesResult,
    createNodesFromFiles,
    DependencyType,
    detectPackageManager,
    escapeGlob,
    hashArray,
    normalizePath,
    type NxJsonConfiguration,
    type PackageManager,
    type ProjectConfiguration,
    type RawProjectGraphDependency,
    readJsonFile,
    type TargetConfiguration,
    type TargetDependencyConfig,
} from '@nx/devkit';
import {
    buildPackageJsonPatterns,
    buildPackageJsonWorkspacesMatcher,
    createProjectRootMappingsFromProjectConfigurations,
    findProjectForPath,
    getFilesInDirectoryUsingContext,
    getNamedInputs,
    globWithWorkspaceContext,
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
import { Array, Cause, Clock, Context, Effect, Equal, FileSystem, Filter, Function, flow, identity, Match, MutableRef, Option, Path, Predicate, pipe, Record, Result, Schema, type Scope, String, Struct, UndefinedOr } from 'effect';
import { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import collection from '#/executors.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import { legible, NxError } from '#/runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Verbs = Readonly<Record<string, Readonly<Record<string, TargetConfiguration>>>>;
type Stated = typeof Stated.Type;
type Anchor = ReturnType<typeof anchored>;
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
const SEPARATOR = '--';
const LISTED = new Intl.ListFormat('en', { type: 'conjunction' });
const COUNTED = new Intl.PluralRules('en');
const DECLARES: Partial<Record<Intl.LDMLPluralRule, string>> & { readonly other: string } = { one: 'declares', other: 'declare' };

// --- [MODELS] --------------------------------------------------------------------------

const Input = Schema.declare((input: unknown): input is NonNullable<TargetConfiguration['inputs']>[number] => Predicate.isString(input) || Predicate.isObject(input));
const Stated = Schema.Record(Schema.String, Schema.Struct({ inputs: Input.pipe(Schema.Array, Schema.mutable, Schema.optionalKey) })).annotate({
    description: "The target rows of a project's package.json nx field or project.json, whose inputs Nx merges over the inferred targets after every plugin",
});
const Overrides = Schema.Struct({ targets: Schema.optionalKey(Stated), nx: Schema.optionalKey(Schema.Struct({ targets: Schema.optionalKey(Stated) })) }).annotate({
    description: 'The nx.targets of a package.json and the targets of a project.json, which Nx merges over the inferred targets in that order',
});
const Parsed = Schema.fromJsonString(Schema.JsonObject);
const Named = Schema.fromJsonString(Schema.Struct({ name: Schema.String })).annotate({ description: 'The name field of a package.json' });

// --- [SERVICES] ------------------------------------------------------------------------

const Root = Context.Reference<string>('@rasm/nx/Root', { defaultValue: cwd });
const hostPath = Path.Path.pipe(Effect.service, Effect.provide(pathLayer), Effect.runSync);
const evaluated = Effect.runSync(Clock.currentTimeMillis);

// --- [OPERATIONS] ----------------------------------------------------------------------

const inside = (folder: string) => (file: string) => Option.isSome(hostPath.resolveWithin(folder, hostPath.relative(folder, file)));

const below = (folder: string) => Predicate.and(inside(folder), (file: string) => relative(folder, file) !== '');

const contains = (folder: string) => {
    const pattern = new RegExp(`^${folder.split('{projectName}').map(RegExp.escape).join('.+')}(?:/|$)`, 'u');
    return (at: string) => pattern.test(at);
};

const within = (at: string) => inside('.')(at) && !at.split('/').includes('node_modules');

const hashable = (at: string) => within(at) && at !== getRootTsConfigFileName();

const child = (root: string) => (at: string) => posix.relative(root, posix.dirname(at)) === '';

const based = (output: string) => Array.takeWhile(output.split('/'), (segment) => escapeGlob(segment) === segment).join('/');

const joined: { (that: Verbs): (self: Verbs) => Verbs; (self: Verbs, that: Verbs): Verbs } = Function.dual(2, (self: Verbs, that: Verbs): Verbs => Record.union(self, that, (base, stated) => Record.union(base, stated, (held, over) => mergeTargetConfigurations(over, held))));

const line = (argv: readonly string[]) => argv.map(quoteShellArg).join(' ');

const templated = (root: string) => (at: string) => (root !== '.' && inside(root)(at) ? posix.join('{projectRoot}', posix.relative(root, at)) : posix.join('{workspaceRoot}', at));

const namedInput = (root: string, context: CreateNodesContext) => ('production' in getNamedInputs(resolve(context.workspaceRoot, root), context) ? 'production' : 'default');

const tagged = ({ release }: NxJsonConfiguration) => Array.dedupe([...Array.ensure(release?.projects ?? []), ...Object.values(release?.groups ?? {}).flatMap(({ projects }) => Array.ensure(projects))].filter((selector) => selector.startsWith('tag:')).map((selector) => selector.slice('tag:'.length)));

const anchored = (workspaceRoot: string) => {
    const member = buildPackageJsonWorkspacesMatcher(buildPackageJsonPatterns(workspaceRoot, (file: string) => readJsonFile<PackageJson>(join(workspaceRoot, file))));
    const holds = (root: string) => existsSync(join(workspaceRoot, root, 'project.json')) || (member(posix.join(root, 'package.json')) && existsSync(join(workspaceRoot, root, 'package.json')));
    const packages = new Map<string, Map<string, Option.Option<{ readonly packageJson: PackageJson; readonly folder: string }>>>();
    return {
        workspaceRoot,
        exec: EXEC[detectPackageManager(workspaceRoot)],
        holds,
        held: (specifier: string, from: string) =>
            packages
                .getOrInsertComputed(from, () => new Map())
                .getOrInsertComputed(specifier, () =>
                    Option.liftThrowable(readModulePackageJson)(specifier, [from]).pipe(
                        Option.map(({ path, packageJson }) => ({ packageJson, folder: dirname(path) })),
                        Option.filter(Predicate.mapInput(Predicate.and(within, holds), ({ folder }) => normalizePath(relative(workspaceRoot, folder)))),
                    ),
                ),
        configs: new Map() satisfies RawTsconfigJsonCache,
    } as const;
};

const above = (folder: string): readonly string[] =>
    Array.unfold(
        Option.some(folder),
        Option.map((at: string) => [at, Option.liftPredicate(posix.dirname(at), (up) => up !== at)] as const),
    );

const extended = Effect.fnUntraced(function* ({ workspaceRoot, configs }: Anchor, root: string) {
    const { walkTsconfigExtendsChain } = yield* Effect.promise(() => import('@nx/js/internal'));
    const files: string[] = [];
    Option.toArray(Array.findFirst(above(root), (at) => Option.liftPredicate(join(workspaceRoot, at, 'tsconfig.json'), existsSync))).forEach((config) =>
        walkTsconfigExtendsChain(
            config,
            (at) => {
                files.push(at);
                return 'continue';
            },
            { jsonCache: configs },
        ),
    );
    return files.map((at) => normalizePath(relative(workspaceRoot, at))).filter(hashable);
});

const caching = Effect.fnUntraced(function* <C extends Read, X = never>({
    name,
    modules,
    options,
    extra = () => Effect.succeed([]),
    steady = Function.constUndefined,
    keep = Function.constTrue,
    depth = 1,
}: {
    readonly name: string;
    readonly modules: readonly string[];
    readonly options?: unknown;
    readonly extra?: (entry: C, root: string) => Effect.Effect<readonly string[], X | NxError>;
    readonly steady?: () => unknown;
    readonly keep?: (entry: C) => boolean;
    readonly depth?: number;
}) {
    const root = yield* Root;
    const files = [import.meta.filename, ...(yield* Effect.forEach(modules, (module) => hostPath.fromFileUrl(new URL(module))))];
    const digest = hashArray([...files.flatMap((file) => Array.fromNullishOr(hashFile(file))), hashObject({ options })]);
    const loaded = yield* Effect.sync(() => files.every((file) => statSync(file).mtimeMs <= evaluated));
    const [stored, reading] = [MutableRef.make(false), steady()];
    const cache = yield* Effect.acquireRelease(
        Effect.sync(() => new PluginCache<readonly (C & { readonly stamp: string })[]>(join(workspaceDataDirectoryForWorkspace(root), name))),
        (opened) => Effect.sync(() => opened.writeToDisk()).pipe(Effect.when(Effect.sync(() => MutableRef.get(stored) && steady() === reading))),
    );
    const slot = (key: string) => hashArray([root, digest, key]);
    const cached = (key: string) => (loaded ? (cache.get(slot(key)) ?? []) : []);
    const sourced = (entries: readonly C[]) =>
        Array.match(
            entries.filter(({ sources }) => Array.isReadonlyArrayNonEmpty(sources)),
            {
                onEmpty: () => Effect.succeed(new Map<C, string>()),
                onNonEmpty: (held) =>
                    Effect.map(
                        Effect.tryPromise({
                            try: () =>
                                hashMultiGlobWithWorkspaceContext(
                                    root,
                                    held.map(({ sources }) => [...sources]),
                                ),
                            catch: NxError.of({ _tag: 'Failed', step: 'hash' }, root),
                        }),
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
                Effect.succeed(loaded && keep(read)),
            );
            return entry;
        });
    const sorted = ([key, entry]: readonly [string, Option.Option<C & { readonly stamp: string }>]) => Option.match(entry, { onNone: () => Result.fail(key), onSome: (hit) => Result.succeed([key, Result.succeed(hit)] as const) });
    const renewed = <F>([key, result]: readonly [string, Result.Result<C, F>]): Effect.Effect<Result.Result<C & { readonly stamp: string }, F>, X | NxError> => Result.match(result, { onFailure: (failure) => Effect.succeed(Result.fail(failure)), onSuccess: flow(store(key), Effect.map(Result.succeed)) });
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
        return yield* Effect.tryPromise({
            try: () => createNodesFromFiles((file) => entered(Effect.provideService(infer(file, pass, settings, context, anchor, selected), Root, context.workspaceRoot)), selected, settings, context),
            catch: (cause) => (cause instanceof AggregateCreateNodesError ? cause : new AggregateCreateNodesError([[null, legible(cause)]], [])),
        });
    });

const manifested = Effect.fnUntraced(function* (workspaceRoot: string, root: string) {
    const fs = yield* FileSystem.FileSystem;
    const read = (file: string) =>
        fs.readFileString(join(workspaceRoot, root, file)).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
            Effect.flatMap(Schema.decodeEffect(Parsed)),
            Effect.flatMap((json) => Effect.map(Schema.decodeEffect(Overrides)(json), (overrides) => ({ json, overrides }))),
            Effect.catchTag('SchemaError', (cause) => new Cause.UnknownError(cause, `${posix.join(root, file)} states targets Nx cannot read`)),
        );
    const [manifest, project] = yield* Effect.all([read('package.json'), read('project.json')], { concurrency: 'unbounded' });
    return { stated: Record.union(manifest.overrides.nx?.targets ?? {}, project.overrides.targets ?? {}, (fromPackage, fromProject) => mergeTargetConfigurations(fromProject, fromPackage)), manifest: manifest.json };
});

const globbed = (root: string, patterns: readonly string[], exclude: readonly string[] = []) => Effect.tryPromise({ try: () => globWithWorkspaceContext(root, [...patterns], [...exclude]), catch: NxError.of({ _tag: 'Failed', step: 'glob' }, root) });
const listed = (root: string, folder: string) => Effect.tryPromise({ try: () => getFilesInDirectoryUsingContext(root, folder), catch: NxError.of({ _tag: 'Failed', step: 'list' }, folder) });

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
    const written = Record.collect(verbs, (verb, tools) => Record.keys(Record.filter(tools, ({ outputs = [] }) => outputs.length > 0)).map((tool) => ({ tool, name: `${verb}${SEPARATOR}${tool}` }))).flat();
    const removed = written.map(Struct.get('name'));
    const owners = Array.dedupe(written.map(Struct.get('tool')));
    const removal = Array.match(removed, { onEmpty: Array.empty<string>, onNonEmpty: (names) => [`removes the outputs ${LISTED.format(names)} ${DECLARES[COUNTED.select(names.length)] ?? DECLARES.other}`] });
    const cleaned = (row: TargetConfiguration<Readonly<Record<string, unknown>>>): TargetConfiguration => ({
        executor: EXECUTORS.clean,
        inputs: [{ externalDependencies: [] }],
        ...row,
        options: { ...(Array.isReadonlyArrayNonEmpty(removed) && { targets: removed }), ...row.options },
        metadata: {
            help: { command: `${exec} nx run --help`, example: { options: { targets: removed } } },
            ...row.metadata,
            description: String.capitalize([...removal, ...Array.fromNullishOr(row.metadata?.description).map(String.uncapitalize)].join(', and ')),
        },
    });
    const stated = verbs['clean'] ?? {};
    const rows = Record.isEmptyRecord(stated) && Array.isReadonlyArrayNonEmpty(removed) ? { [Predicate.isTupleOf(owners, 1) ? owners[0] : technology]: {} } : stated;
    return {
        ...verbs,
        clean: Record.map(rows, cleaned),
        attach: Record.map(verbs['attach'] ?? {}, (row): TargetConfiguration => {
            const target = { executor: EXECUTORS.attach, inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }], ...row };
            const globs = target.inputs.flatMap((input) => (Predicate.hasProperty(input, 'dependentTasksOutputFiles') && input.dependentTasksOutputFiles !== '**/*' ? [input.dependentTasksOutputFiles] : []));
            const files = Array.match(globs, { onEmpty: () => 'the files', onNonEmpty: (held) => `the files matching ${LISTED.format(held)}` });
            const writers = (row.dependsOn ?? []).map((entry: string | TargetDependencyConfig) =>
                Match.value(entry).pipe(
                    Match.when(Predicate.isString, (name) => name),
                    Match.when({ dependencies: true }, ({ target: name }) => `${name} of each dependency`),
                    Match.when({ projects: Match.defined }, ({ target: name, projects }) => `${name} of ${LISTED.format(Array.ensure(projects))}`),
                    Match.orElse(({ target: name }) => name),
                ),
            );
            return {
                ...target,
                metadata: {
                    description: `Uploads ${files} ${LISTED.format(writers)} wrote to the GitHub release of the tag nx release made for the project at the checked-out commit with gh release upload, creating that release with gh release create where none exists`,
                    help: { command: 'gh release upload --help', example: { options: { dryRun: true } } },
                    ...row.metadata,
                },
            };
        }),
    };
};

const aggregated = (verbs: Verbs, stated: Stated, technology: string, anchor: Anchor, own: Readonly<Record<string, TargetConfiguration>> = {}): Record<string, TargetConfiguration> => {
    const unstated = ['default', '^default'];
    const provided = (target: TargetConfiguration): TargetConfiguration =>
        Option.fromUndefinedOr(target.executor).pipe(
            Option.map(parseExecutor),
            Option.flatMap(([provider]) => anchor.held(provider, anchor.workspaceRoot)),
            Option.map(({ packageJson, folder }) => [packageJson.name, ...pipe(Record.keys(packageJson.dependencies ?? {}), Array.filterMap(Filter.fromPredicateOption((name: string) => Option.map(anchor.held(name, folder), (linked) => linked.packageJson.name))))]),
            Option.match({ onNone: () => target, onSome: (projects) => ({ ...target, inputs: [...(target.inputs ?? unstated), { input: 'default', projects }] }) }),
        );
    const rows = Record.collect(filled(verbs, technology, anchor.exec), (verb, tools) =>
        Record.collect(Record.map(tools, provided), (tool, target) => ({
            verb,
            name: `${verb}${SEPARATOR}${tool}`,
            target: { ...target, metadata: { technologies: [technology], ...target.metadata } },
            inputs: mergeTargetConfigurations(stated[`${verb}${SEPARATOR}${tool}`] ?? {}, { ...target, inputs: target.inputs ?? unstated }).inputs ?? [],
        })),
    ).flat();
    const inferred = new Set(rows.map(Struct.get('name')));
    const declared = Array.filterMap(Record.toEntries(stated), ([name, { inputs = unstated }]) => {
        const [verb = '', ...tool] = name.split(SEPARATOR);
        return Array.isReadonlyArrayNonEmpty(tool) && !inferred.has(name) ? Result.succeed({ verb, inputs }) : Result.failVoid;
    });
    return {
        ...Record.map(Array.groupBy([...rows, ...declared], Struct.get('verb')), (members, verb): TargetConfiguration => ({
            dependsOn: [{ target: `${verb}${SEPARATOR}*`, params: 'forward' }],
            inputs: ['...', ...Array.dedupe(members.flatMap(Struct.get('inputs')).map((entry) => (Predicate.hasProperty(entry, 'dependentTasksOutputFiles') ? { ...entry, transitive: true } : entry)))],
        })),
        ...Record.fromIterableWith(rows, ({ name, target }) => [name, target] as const),
        ...Record.map(own, provided),
    };
};

const projected = (root: string, technology: string, verbs: Verbs, stated: Stated, anchor: Anchor, extra: Partial<ProjectConfiguration> = {}) => ({ root, metadata: { technologies: [technology] }, ...extra, targets: aggregated(verbs, stated, technology, anchor) }) satisfies ProjectConfiguration;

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

export {
    above,
    aggregated,
    type Anchor,
    anchored,
    based,
    below,
    caching,
    contains,
    EXECUTORS,
    executors,
    extended,
    globbed,
    hashable,
    inferring,
    inferringFiles,
    inside,
    joined,
    line,
    listed,
    linking,
    manifested,
    Named,
    namedInput,
    child,
    parsed,
    type Pass,
    PLATFORM,
    projected,
    required,
    Root,
    Stated,
    tagged,
    templated,
    type Verbs,
    within,
};
