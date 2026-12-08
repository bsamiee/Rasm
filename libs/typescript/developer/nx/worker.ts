import { existsSync, realpathSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { isAbsolute, join, posix, relative, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorker';
import { readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Cause, Context, Duration, Effect, Function, Layer, ManagedRuntime, Number, Option, Predicate, RcRef, Record, Result, Schema, Struct } from 'effect';
import { Rpc, RpcClient, RpcGroup, RpcServer } from 'effect/rpc';
import { findImports } from 'nx/src/native';
import { paths } from '#/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type ModuleEdge = readonly [url: string, specifier: string];

type Reply = Record.ReadonlyRecord<string, unknown> & { readonly loaded?: readonly string[] };

// --- [MODELS] --------------------------------------------------------------------------

const Evaluations = RpcGroup.make(
    Rpc.make('Evaluate', {
        payload: {
            worker: Schema.String,
            env: Schema.Record(Schema.String, Schema.String),
            source: Schema.optionalKey(Schema.Struct({ workspaceRoot: Schema.String, entry: Schema.String })),
            task: Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)),
        },
        success: Schema.Struct({ value: Schema.fromJsonString(Schema.Unknown), loaded: Schema.Array(Schema.String) }),
        error: Schema.ErrorInstance(),
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Evaluator extends Context.Service<Evaluator>()('@rasm/nx/worker/Evaluator', {
    make: Effect.fnUntraced(function* (threads: ReadonlySet<Worker>) {
        const held = yield* RcRef.make({
            acquire: Effect.acquireRelease(
                Effect.sync(() => {
                    threads.forEach((thread) => {
                        thread.ref();
                    });
                }),
                () =>
                    Effect.sync(() => {
                        threads.forEach((thread) => {
                            thread.unref();
                        });
                    }),
            ),
        });
        const client = yield* RpcClient.make(Evaluations);
        return (payload: Parameters<typeof client.Evaluate>[0]) => RcRef.get(held).pipe(Effect.andThen(client.Evaluate(payload)), Effect.scoped);
    }),
}) {
    static readonly layer = (sizing: Parameters<typeof RpcClient.layerProtocolWorker>[0]) => {
        const threads = new Set<Worker>();
        return Layer.effect(Evaluator, Evaluator.make(threads)).pipe(
            Layer.provide(RpcClient.layerProtocolWorker(sizing)),
            Layer.provide(
                layer(() => {
                    const thread = new Worker(new URL(import.meta.url), { env: { ...env, NODE_OPTIONS: [...Array.fromNullishOr(env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning'].join(' ') } });
                    threads.add(
                        thread.once('exit', () => {
                            threads.delete(thread);
                        }),
                    );
                    return thread;
                }),
            ),
        );
    };
}

const pooled = ManagedRuntime.make(Evaluator.layer({ minSize: 1, maxSize: Number.clamp(Math.ceil(availableParallelism() / 2), { minimum: 2, maximum: 8 }), timeToLive: Duration.infinity }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const walkStaticGraph = (staticGraph: ReadonlyMap<string, ReadonlyMap<string, string>>, frontier: readonly string[], seen: ReadonlySet<string>): readonly ModuleEdge[] =>
    Array.match(frontier, {
        onEmpty: Array.empty<ModuleEdge>,
        onNonEmpty: (urls) => {
            const edges = urls.flatMap((current) => [...(staticGraph.get(current)?.entries() ?? [])]).filter(([url]) => !seen.has(url));
            const unique = Array.dedupeWith(edges, ([left], [right]) => left === right);
            const nextUrls = unique.map(([url]) => url);
            return [...unique, ...walkStaticGraph(staticGraph, nextUrls, seen.union(new Set(nextUrls)))];
        },
    });

const findPackages = ({ workspaceRoot, file, specifiers, loaded }: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[] }) => {
    const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [paths.library.name]: loaded.map((at) => join(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
    const found = [...specifiers.map((specifier) => [specifier, join(workspaceRoot, file)] as const), ...scanned].filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(paths.findManifest(specifier, from)));
    const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
    const [packages, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
        const { name } = readJsonFile<PackageJson>(at);
        return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
    });
    return { installed, packages: Array.dedupe(packages), projects: Array.dedupe(projects) };
};

const configInputs = Effect.fnUntraced(function* ({
    workspaceRoot,
    root,
    input,
    loaded,
    packages,
    folders = [root],
    codegen = 'codegen{,--*}',
    jsonCache = new Map(),
}: {
    readonly workspaceRoot: string;
    readonly root: string;
    readonly input: string;
    readonly loaded: readonly string[];
    readonly packages: readonly string[];
    readonly folders?: readonly string[];
    readonly codegen?: string;
    readonly jsonCache?: RawTsconfigJsonCache;
}) {
    const [{ walkTsconfigExtendsChain }, { getRootTsConfigFileName }] = yield* Effect.all([Effect.promise(() => import('@nx/js/internal')), Effect.promise(() => import('nx/src/plugins/js/utils/typescript'))]);
    const probes = folders.filter(paths.isWorkspacePath).map((folder) =>
        Array.span(
            [folder, ...paths.ancestors(folder)].map((at) => posix.join(at, 'tsconfig.json')),
            (at) => !existsSync(join(workspaceRoot, at)),
        ),
    );
    const extended: string[] = [];
    Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).forEach((config) =>
        walkTsconfigExtendsChain(
            join(workspaceRoot, config),
            (at) => {
                extended.push(paths.relativize(workspaceRoot, at));
                return 'continue';
            },
            { jsonCache },
        ),
    );
    const outside = (at: string) => paths.isWorkspacePath(at) && posix.dirname(at) !== root;
    return {
        dependsOn: [codegen, `^${codegen}`] as const,
        inputs: [
            `^${input}`,
            ...loaded.filter(outside).map((at) => posix.join('{workspaceRoot}', at)),
            ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(getRootTsConfigFileName()))
                .filter(outside)
                .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
            { dependentTasksOutputFiles: '**/*', transitive: true },
            { externalDependencies: [...packages] },
        ],
        tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(paths.isWorkspacePath),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Object.assign(
    Effect.fnUntraced(function* <S extends Schema.Decoder<object>>({
        worker,
        reply,
        task = {},
        fresh = false,
        source,
    }: {
        readonly worker: string;
        readonly reply: S;
        readonly task?: Record.ReadonlyRecord<string, unknown>;
        readonly fresh?: boolean;
        readonly source?: { readonly workspaceRoot: string; readonly file: string };
    }) {
        const call = Evaluator.use((run) => run({ worker, env: Record.filter(env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) }));
        const answer = yield* fresh ? Effect.provide(call, Evaluator.layer({ size: 1 })) : Effect.provideContext(call, yield* pooled.contextEffect);
        const decoded = yield* Schema.decodeUnknownEffect(reply)(answer.value);
        return { ...decoded, loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => paths.relativize(source.workspaceRoot, at))]).filter(paths.isWorkspacePath) };
    }),
    { configInputs, findPackages },
);

if (import.meta.main) {
    const staticGraph = new Map<string, Map<string, string>>();
    const recording: { edges: ModuleEdge[]; run: number; root: Option.Option<string> } = { edges: [], run: 0, root: Option.none() };
    const busts = (at: string) => Option.exists(recording.root, (root) => paths.isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));
    const { cache } = createRequire(import.meta.url);
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            const url = new URL(resolved.url);
            recording.edges.push([resolved.url, specifier]);
            Option.match(Option.fromUndefinedOr(context.parentURL).pipe(Option.filter(() => !specifier.startsWith('file://') && !isAbsolute(specifier))), {
                onNone: Function.constVoid,
                onSome: (parentUrl) => {
                    staticGraph.getOrInsertComputed(parentUrl, () => new Map()).set(resolved.url, specifier);
                },
            });
            url.searchParams.set('evaluation', `${recording.run}`);
            return resolved.format !== 'builtin' && url.protocol === 'file:' && Option.exists(Option.liftThrowable(fileURLToPath)(resolved.url), busts) ? { ...resolved, url: url.href } : resolved;
        },
    });
    runMain(
        RpcServer.layer(Evaluations, { disableFatalDefects: true }).pipe(
            Layer.provide(
                Evaluations.toLayer({
                    Evaluate: ({ worker, env: stated, source, task }) => {
                        const failed = (cause: unknown) => new Cause.UnknownError(cause, source?.entry ?? worker);
                        return Effect.gen(function* () {
                            const { handle } = yield* Effect.promise((): Promise<{ readonly handle: (task: Record.ReadonlyRecord<string, unknown>, edges: () => readonly ModuleEdge[]) => Reply | Promise<Reply> | Effect.Effect<Reply, Error> }> => import(worker));
                            Record.keys({ ...env }).forEach((key) => {
                                Reflect.deleteProperty(env, key);
                            });
                            Object.assign(env, stated);
                            Object.assign(recording, { edges: [], run: recording.run + 1, root: Option.map(Option.fromUndefinedOr(source), ({ workspaceRoot }) => realpathSync(workspaceRoot)) });
                            Record.keys({ ...cache })
                                .filter(busts)
                                .forEach((key) => {
                                    Reflect.deleteProperty(cache, key);
                                });
                            const entryUrls = Array.fromNullishOr(source?.entry).map((at) => pathToFileURL(at).href);
                            const edges = () => {
                                const direct = Array.dedupeWith(
                                    recording.edges.filter(([url]) => !entryUrls.includes(url)),
                                    ([left], [right]) => left === right,
                                );
                                const initialUrls = [...entryUrls, ...direct.map(([url]) => url)];
                                return [...direct, ...walkStaticGraph(staticGraph, initialUrls, new Set(initialUrls))];
                            };
                            const answered = yield* Effect.suspend(() => {
                                const outcome = handle({ ...source, ...task }, edges);
                                return Effect.isEffect(outcome) ? outcome : Effect.promise(() => Promise.resolve(outcome));
                            }).pipe(
                                Effect.ensuring(
                                    Effect.sync(() => {
                                        recording.root = Option.none();
                                    }),
                                ),
                            );
                            return { value: Struct.omit(answered, ['loaded']), loaded: Array.dedupe([...(answered.loaded ?? []), ...Array.getSomes(edges().map(([url]) => Option.liftThrowable(fileURLToPath)(url)))]) };
                        }).pipe(
                            Effect.scoped,
                            Effect.mapError(failed),
                            Effect.catchDefect((defect) => Effect.fail(failed(defect))),
                        );
                    },
                }),
            ),
            Layer.provide(RpcServer.layerProtocolWorkerRunner),
            Layer.provide(Layer.unwrap(Effect.promise(() => import('@effect/platform-node/NodeWorkerRunner')).pipe(Effect.map(Struct.get('layer'))))),
            Layer.launch,
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
