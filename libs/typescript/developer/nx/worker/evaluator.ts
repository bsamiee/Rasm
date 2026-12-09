import { realpathSync, statSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { isAbsolute, relative, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeWorker';
import { hashObject } from '@nx/devkit/internal';
import { Array, Cause, Context, Duration, Effect, Function, Layer, ManagedRuntime, Number, Option, RcRef, Record, Schema, Struct } from 'effect';
import { Rpc, RpcClient, RpcGroup, RpcServer } from 'effect/rpc';
import { paths } from '#/workspace/paths';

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

class Evaluator extends Context.Service<Evaluator>()('@rasm/nx/worker/evaluator', {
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
                    const thread = new Worker(new URL(import.meta.url), {
                        env: { ...env, NODE_DISABLE_COMPILE_CACHE: '1', NODE_OPTIONS: [...Array.fromNullishOr(env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning'].join(' ') },
                    });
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

    static readonly pooled = ManagedRuntime.make(Evaluator.layer({ minSize: 1, maxSize: Number.clamp(Math.ceil(availableParallelism() / 2), { minimum: 2, maximum: 8 }), timeToLive: Duration.infinity }));
}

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

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    const staticGraph = new Map<string, Map<string, string>>();
    const cjsMtimes = new Map<string, { readonly mtimeMs: number; readonly envHash: string }>();
    const recording: { edges: ModuleEdge[]; envHash: string; entryUrl: Option.Option<string>; root: Option.Option<string> } = { edges: [], envHash: '', entryUrl: Option.none(), root: Option.none() };
    const busts = (at: string) => Option.exists(recording.root, (root) => paths.isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));
    const { cache } = createRequire(import.meta.url);
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            const url = new URL(resolved.url);
            const filePath = Option.liftThrowable(fileURLToPath)(resolved.url);
            const rewritten = resolved.format !== 'builtin' && url.protocol === 'file:' && Option.exists(filePath, busts);
            if (rewritten) {
                const mtime = Option.flatMap(
                    filePath,
                    Option.liftThrowable((at: string) => statSync(at).mtimeMs),
                ).pipe(Option.getOrElse(() => 0));
                const isEntry = Option.contains(recording.entryUrl, `${url.origin}${url.pathname}`);
                url.searchParams.set('evaluation', isEntry ? `${mtime}:${recording.envHash}` : `${mtime}`);
            }
            const targetUrl = rewritten ? url.href : resolved.url;
            recording.edges.push([targetUrl, specifier]);
            Option.match(Option.fromUndefinedOr(context.parentURL).pipe(Option.filter(() => !specifier.startsWith('file://') && !isAbsolute(specifier))), {
                onNone: Function.constVoid,
                onSome: (parentUrl) => {
                    staticGraph.getOrInsertComputed(parentUrl, () => new Map()).set(targetUrl, specifier);
                },
            });
            return rewritten ? { ...resolved, url: targetUrl } : resolved;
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
                            const envHash = hashObject(stated);
                            const entryUrl = Option.map(Option.fromUndefinedOr(source), ({ entry }) => pathToFileURL(entry).href);
                            Object.assign(recording, {
                                edges: [],
                                envHash,
                                entryUrl,
                                root: Option.map(Option.fromUndefinedOr(source), ({ workspaceRoot }) => realpathSync(workspaceRoot)),
                            });
                            Record.keys({ ...cache })
                                .filter((key) => {
                                    if (!busts(key)) {
                                        return false;
                                    }
                                    const mtimeMs = Option.liftThrowable((at: string) => statSync(at).mtimeMs)(key).pipe(Option.getOrElse(() => -1));
                                    const isEntry = Option.contains(entryUrl, pathToFileURL(key).href);
                                    const prior = cjsMtimes.get(key);
                                    cjsMtimes.set(key, { mtimeMs, envHash });
                                    return prior === undefined || prior.mtimeMs !== mtimeMs || (isEntry && prior.envHash !== envHash);
                                })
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
                                        recording.entryUrl = Option.none();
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

export { Evaluator };
