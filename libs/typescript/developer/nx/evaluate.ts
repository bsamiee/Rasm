import { isAbsolute, join, relative, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, Worker } from 'node:worker_threads';
import { Array, Cause, Context, Duration, Effect, Filter, Formatter, Function, Layer, ManagedRuntime, Option, Pool, Predicate, RcRef, Record, Result, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ModuleEdge = readonly [url: string, specifier: string];

type Reply = Record.ReadonlyRecord<string, unknown> & { readonly loaded?: readonly string[] };

type Evaluation = {
    readonly worker: string;
    readonly env: Record.ReadonlyRecord<string, string>;
    readonly source?: { readonly workspaceRoot: string; readonly entry: string };
    readonly task: Record.ReadonlyRecord<string, unknown>;
};

type WorkerResponse = { readonly id: number; readonly ok: true; readonly value: unknown; readonly loaded: readonly string[] } | { readonly id: number; readonly ok: false; readonly error: unknown };

type SourceTools = {
    readonly cache: NodeJS.Dict<NodeJS.Module>;
    readonly hashObject: (obj: object | null | undefined) => string;
    readonly realpathSync: (path: string) => string;
    readonly statSync: (path: string) => { readonly mtimeMs: number };
    readonly isContained: (relativePath: string) => boolean;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_CACHE_ENTRIES = 512;
const MAX_WORKER_EVALUATIONS = 512;

// --- [SERVICES] ------------------------------------------------------------------------

class Evaluator extends Context.Service<Evaluator>()('@rasm/nx/evaluate/Evaluator', {
    make: Effect.fnUntraced(function* (fresh: boolean) {
        const threads = new Set<Worker>();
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
        const acquire = Effect.acquireRelease(
            Effect.sync(() => {
                const thread = new Worker(new URL(import.meta.url), {
                    env: { ...env, NODE_OPTIONS: [...Array.fromNullishOr(env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning', '--experimental-import-meta-resolve'].join(' ') },
                });
                thread.unref();
                threads.add(thread);
                const pending = new Map<number, (response: WorkerResponse) => void>();
                const state = { nextId: 0, alive: true };
                const close = () => {
                    state.alive = false;
                    threads.delete(thread);
                };
                const failAll = (error: unknown) => {
                    close();
                    pending.forEach((finish, id) => {
                        pending.delete(id);
                        finish({ id, ok: false, error });
                    });
                };
                thread.on('message', (response: WorkerResponse) => {
                    const finish = pending.get(response.id);
                    pending.delete(response.id);
                    finish?.(response);
                });
                thread.on('error', failAll);
                thread.on('exit', (code) => failAll(new Error(`Evaluator worker exited with code ${code}`)));
                return {
                    thread,
                    pending,
                    isAlive: () => state.alive && state.nextId < MAX_WORKER_EVALUATIONS,
                    takeId: () => {
                        const next = state.nextId + 1;
                        state.nextId = next;
                        return next;
                    },
                    close,
                };
            }),
            (handle) => Effect.sync(handle.close).pipe(Effect.andThen(Effect.promise(() => handle.thread.terminate().then(Function.constVoid)))),
        );
        const pool = yield* fresh ? Pool.make({ acquire, size: 1 }) : Pool.makeWithTTL({ acquire, min: 1, max: 2, timeToLive: Duration.infinity });

        const dispatch = (payload: Evaluation): Effect.Effect<{ readonly value: unknown; readonly loaded: readonly string[] }, Cause.UnknownError> =>
            Pool.get(pool).pipe(
                Effect.flatMap((handle) =>
                    handle.isAlive()
                        ? Effect.callback<{ readonly value: unknown; readonly loaded: readonly string[] }, Cause.UnknownError>((resume) => {
                              handle.thread.ref();
                              const id = handle.takeId();
                              handle.pending.set(id, (response) => {
                                  resume(response.ok ? Effect.succeed({ value: response.value, loaded: response.loaded }) : Effect.fail(new Cause.UnknownError(response.error, payload.source?.entry ?? payload.worker)));
                              });
                              Result.try(() => handle.thread.postMessage({ id, ...payload } satisfies Evaluation & { readonly id: number }, [])).pipe(
                                  Result.match({
                                      onSuccess: Function.constVoid,
                                      onFailure: (error) => {
                                          handle.pending.delete(id);
                                          resume(Effect.fail(new Cause.UnknownError(error, payload.source?.entry ?? payload.worker)));
                                      },
                                  }),
                              );
                              return Effect.sync(() => {
                                  handle.pending.delete(id);
                              });
                          }).pipe(Effect.tapError(() => pool.pipe(Pool.invalidate(handle), Effect.when(Effect.sync(() => !handle.isAlive())))))
                        : pool.pipe(Pool.invalidate(handle), Effect.andThen(Effect.suspend(() => dispatch(payload)))),
                ),
                Effect.scoped,
            );

        return (payload: Evaluation) => RcRef.get(held).pipe(Effect.andThen(dispatch(payload)), Effect.scoped);
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const pooled = Evaluator.make(false).pipe(Layer.effect(Evaluator), ManagedRuntime.make);

// --- [OPERATIONS] ----------------------------------------------------------------------

const putLru = <K, V>(store: Map<K, V>, key: K, value: V, limit = MAX_CACHE_ENTRIES): V => {
    store.delete(key);
    store.set(key, value);
    Option.fromUndefinedOr(store.size > limit ? store.keys().next().value : undefined).pipe(Option.map((oldest) => store.delete(oldest)));
    return value;
};

const getOrPutLru = <K, V>(store: Map<K, V>, key: K, create: () => V, limit = MAX_CACHE_ENTRIES): V =>
    Option.fromUndefinedOr(store.get(key)).pipe(
        Option.map((value) => putLru(store, key, value, limit)),
        Option.getOrElse(() => putLru(store, key, create(), limit)),
    );

const walkStaticGraph = (staticGraph: ReadonlyMap<string, ReadonlyMap<string, string>>, frontier: readonly string[], seen: ReadonlySet<string>): readonly ModuleEdge[] =>
    Array.match(frontier, {
        onEmpty: Array.empty<ModuleEdge>,
        onNonEmpty: (urls) => {
            const edges = urls.flatMap((current) => [...(staticGraph.get(current)?.entries() ?? [])]).filter(([url]) => !seen.has(url));
            const unique = [...new Map(edges)];
            const nextUrls = unique.map(([url]) => url);
            return [...unique, ...walkStaticGraph(staticGraph, nextUrls, seen.union(new Set(nextUrls)))];
        },
    });

// --- [EVALUATION] ----------------------------------------------------------------------

const evaluate = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>({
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
    const answer = yield* fresh ? Effect.provideServiceEffect(call, Evaluator, Evaluator.make(fresh)).pipe(Effect.scoped) : Effect.provideContext(call, yield* pooled.contextEffect);
    const { NxWorkspace } = yield* Effect.promise(() => import('#/workspace'));
    const decoded = yield* Schema.decodeUnknownEffect(reply)(answer.value);
    return { ...decoded, loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => NxWorkspace.relativize(source.workspaceRoot, at))]).filter(NxWorkspace.isWorkspacePath) };
});

if (import.meta.main && parentPort !== null) {
    const port = parentPort;
    const staticGraph = new Map<string, Map<string, string>>();
    const realpaths = new Map<string, string>();
    const cjsMtimes = new Map<string, { readonly mtimeMs: number; readonly envHash: string }>();
    const recording: { tools: Option.Option<SourceTools>; edges: ModuleEdge[]; source: Option.Option<{ readonly entry: string; readonly envHash: string; readonly root: string }> } = {
        tools: Option.none(),
        edges: [],
        source: Option.none(),
    };
    const busts = (isContained: (relativePath: string) => boolean) => (at: string) => Option.exists(recording.source, ({ root }) => isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));

    port.on('message', ({ id, worker, env: stated, source, task }: Evaluation & { readonly id: number }) => {
        const toolsPromise: Promise<Option.Option<SourceTools>> =
            source === undefined
                ? Promise.resolve(Option.none())
                : Option.match(recording.tools, {
                      onSome: (tools) => Promise.resolve(Option.some(tools)),
                      onNone: () =>
                          Promise.all([import('node:fs'), import('node:module'), import('@nx/devkit/internal'), import('#/workspace')]).then(([{ realpathSync, statSync }, { createRequire, registerHooks }, { hashObject }, { NxWorkspace }]) => {
                              const { cache } = createRequire(import.meta.url);
                              registerHooks({
                                  resolve: (specifier, context, nextResolve) => {
                                      const resolved = nextResolve(specifier, context);
                                      const fileUrl = Option.liftPredicate(resolved.url, (at) => resolved.format !== 'builtin' && at.startsWith('file:'));
                                      const filePath = Option.flatMap(fileUrl, Option.liftThrowable(fileURLToPath)).pipe(Option.filter(busts(NxWorkspace.isContained)));
                                      const targetUrl = Option.map(filePath, (at) => {
                                          const url = new URL(resolved.url);
                                          const mtime = Option.liftThrowable((path: string) => statSync(path).mtimeMs)(at).pipe(Option.getOrElse(() => 0));
                                          const revision = Option.match(recording.source, { onNone: () => `${mtime}`, onSome: ({ entry, envHash }) => (entry === at ? `${mtime}:${envHash}` : `${mtime}`) });
                                          url.searchParams.set('evaluation', revision);
                                          return url.href;
                                      });
                                      const finalUrl = Option.getOrElse(targetUrl, () => resolved.url);
                                      recording.edges.push([finalUrl, specifier]);
                                      (specifier.startsWith('file://') || isAbsolute(specifier) ? [] : Array.fromNullishOr(context.parentURL)).forEach((parentUrl) => {
                                          putLru(
                                              getOrPutLru(staticGraph, parentUrl, () => new Map()),
                                              finalUrl,
                                              specifier,
                                          );
                                      });
                                      return Option.match(targetUrl, { onNone: () => resolved, onSome: (url) => ({ ...resolved, url }) });
                                  },
                              });
                              const tools: SourceTools = { cache, hashObject, realpathSync, statSync, isContained: NxWorkspace.isContained };
                              recording.tools = Option.some(tools);
                              return Option.some(tools);
                          }),
                  });

        toolsPromise
            .then((tools) => Promise.all([Promise.resolve(tools), import(worker)] as const))
            .then(([tools, { handle }]: readonly [Option.Option<SourceTools>, { readonly handle: (task: Record.ReadonlyRecord<string, unknown>, edges: () => readonly ModuleEdge[]) => Reply | Promise<Reply> | Effect.Effect<Reply, Error> }]) => {
                Record.keys<string, unknown>(env).forEach((key) => {
                    Reflect.deleteProperty(env, key);
                });
                Object.assign(env, stated);
                const edges = Option.match(Option.all({ source: Option.fromUndefinedOr(source), tools }), {
                    onNone: () => () => {
                        recording.edges = [];
                        return Array.empty<ModuleEdge>();
                    },
                    onSome: ({ source: current, tools: active }) => {
                        const envHash = active.hashObject(stated);
                        const entry = Option.liftThrowable(active.realpathSync)(current.entry).pipe(Option.getOrElse(() => current.entry));
                        const root = getOrPutLru(realpaths, current.workspaceRoot, () => active.realpathSync(current.workspaceRoot));
                        recording.edges = [];
                        recording.source = Option.some({ entry, envHash, root });
                        Record.keys<string, unknown>(active.cache)
                            .filter(busts(active.isContained))
                            .filter((key) => {
                                const mtimeMs = Option.liftThrowable((at: string) => active.statSync(at).mtimeMs)(key).pipe(Option.getOrElse(() => -1));
                                const isEntry = key === entry;
                                const prior = cjsMtimes.get(key);
                                putLru(cjsMtimes, key, { mtimeMs, envHash });
                                return prior === undefined || prior.mtimeMs !== mtimeMs || (isEntry && prior.envHash !== envHash);
                            })
                            .forEach((key) => {
                                Reflect.deleteProperty(active.cache, key);
                            });
                        const entryUrl = pathToFileURL(entry).href;
                        return () => {
                            const direct = [...new Map(recording.edges.filter(([url]) => url !== entryUrl))];
                            const initialUrls = [entryUrl, ...direct.map(([url]) => url)];
                            return [...direct, ...walkStaticGraph(staticGraph, initialUrls, new Set(initialUrls))];
                        };
                    },
                });
                return Promise.try(() => {
                    const outcome = handle({ ...source, ...task }, edges);
                    return Effect.isEffect(outcome) ? Effect.runPromise(outcome) : outcome;
                }).then((answered) => ({ answered, edges }));
            })
            .then(({ answered, edges }) => {
                port.postMessage(
                    {
                        id,
                        ok: true,
                        value: Struct.omit(answered, ['loaded']),
                        loaded: Array.dedupe([
                            ...(answered.loaded ?? []),
                            ...Array.filterMap(
                                edges(),
                                Filter.fromPredicateOption(([url]) => Option.liftThrowable(fileURLToPath)(url)),
                            ),
                        ]),
                    } satisfies WorkerResponse,
                    [],
                );
                return null;
            })
            .finally(() => {
                recording.source = Option.none();
            })
            .catch((error: unknown) => {
                const fallback = Error.isError(error) ? new Error(error.message, { cause: error.stack }) : new Error(Formatter.format(error));
                Result.try(() => port.postMessage({ id, ok: false, error } satisfies WorkerResponse, [])).pipe(Result.orElse(() => Result.try(() => port.postMessage({ id, ok: false, error: fallback } satisfies WorkerResponse, []))));
            });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
