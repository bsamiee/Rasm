import { isAbsolute, relative, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, Worker } from 'node:worker_threads';
import { Array, Cause, Context, Duration, Effect, Formatter, Function, Layer, ManagedRuntime, Option, Pool, RcRef, Record, Result, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ModuleEdge = readonly [url: string, specifier: string];

type Reply = Record.ReadonlyRecord<string, unknown> & { readonly loaded?: readonly string[] };

type Sizing =
    | {
          readonly size: number;
          readonly concurrency?: number | undefined;
          readonly targetUtilization?: number | undefined;
      }
    | {
          readonly minSize: number;
          readonly maxSize: number;
          readonly concurrency?: number | undefined;
          readonly targetUtilization?: number | undefined;
          readonly timeToLive: Duration.Input;
      };

interface EvaluationPayload {
    readonly worker: string;
    readonly env: Record.ReadonlyRecord<string, string>;
    readonly source?: { readonly workspaceRoot: string; readonly entry: string } | undefined;
    readonly task: Record.ReadonlyRecord<string, unknown>;
}

interface EvaluationResult {
    readonly value: unknown;
    readonly loaded: readonly string[];
}

interface WorkerRequest {
    readonly id: number;
    readonly worker: string;
    readonly env: Record.ReadonlyRecord<string, string>;
    readonly source?: { readonly workspaceRoot: string; readonly entry: string } | undefined;
    readonly task: Record.ReadonlyRecord<string, unknown>;
}

type WorkerResponse = { readonly id: number; readonly ok: true; readonly value: unknown; readonly loaded: readonly string[] } | { readonly id: number; readonly ok: false; readonly error: unknown };

interface SourceTools {
    readonly cache: NodeJS.Dict<NodeJS.Module>;
    readonly hashObject: (obj: object | null | undefined) => string;
    readonly realpathSync: (path: string) => string;
    readonly statSync: (path: string) => { readonly mtimeMs: number };
    readonly isContained: (relativePath: string) => boolean;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Evaluator extends Context.Service<Evaluator>()('@rasm/nx/worker/evaluator', {
    make: Effect.fnUntraced(function* (sizing: Sizing) {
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
                    env: { ...env, NODE_DISABLE_COMPILE_CACHE: '1', NODE_OPTIONS: [...Array.fromNullishOr(env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning'].join(' ') },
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
                    Option.fromUndefinedOr(pending.get(response.id)).pipe(
                        Option.match({
                            onNone: Function.constVoid,
                            onSome: (finish) => {
                                pending.delete(response.id);
                                finish(response);
                            },
                        }),
                    );
                });
                thread.on('error', failAll);
                thread.on('exit', (code) => failAll(new Error(`Evaluator worker exited with code ${code}`)));
                return {
                    thread,
                    pending,
                    isAlive: () => state.alive,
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
        const pool = yield* 'size' in sizing
            ? Pool.make({ acquire, size: sizing.size, concurrency: sizing.concurrency ?? 1, targetUtilization: sizing.targetUtilization })
            : Pool.makeWithTTL({ acquire, min: sizing.minSize, max: sizing.maxSize, timeToLive: sizing.timeToLive, concurrency: sizing.concurrency ?? 1, targetUtilization: sizing.targetUtilization });

        const dispatch = (payload: EvaluationPayload): Effect.Effect<EvaluationResult, Cause.UnknownError> =>
            Pool.get(pool).pipe(
                Effect.flatMap((handle) =>
                    handle.isAlive()
                        ? Effect.callback<EvaluationResult, Cause.UnknownError>((resume) => {
                              handle.thread.ref();
                              const id = handle.takeId();
                              handle.pending.set(id, (response) => {
                                  resume(response.ok ? Effect.succeed({ value: response.value, loaded: response.loaded }) : Effect.fail(new Cause.UnknownError(response.error, payload.source?.entry ?? payload.worker)));
                              });
                              Result.try(() => handle.thread.postMessage({ id, worker: payload.worker, env: payload.env, ...(payload.source !== undefined && { source: payload.source }), task: payload.task } satisfies WorkerRequest, [])).pipe(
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

        return (payload: EvaluationPayload) => RcRef.get(held).pipe(Effect.andThen(dispatch(payload)), Effect.scoped);
    }),
}) {
    static readonly layer = (sizing: Sizing) => Layer.effect(Evaluator, Evaluator.make(sizing));

    static readonly pooled = ManagedRuntime.make(Evaluator.layer({ minSize: 1, maxSize: 2, timeToLive: Duration.infinity }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

(import.meta.main
    ? () => {
          Option.fromNullishOr(parentPort).pipe(
              Option.match({
                  onNone: Function.constVoid,
                  onSome: (port) => {
                      const staticGraph = new Map<string, Map<string, string>>();
                      const realpaths = new Map<string, string>();
                      const cjsMtimes = new Map<string, { readonly mtimeMs: number; readonly envHash: string }>();
                      const recording: { tools: Option.Option<SourceTools>; edges: ModuleEdge[]; envHash: string; entryUrl: Option.Option<string>; root: Option.Option<string> } = {
                          tools: Option.none(),
                          edges: [],
                          envHash: '',
                          entryUrl: Option.none(),
                          root: Option.none(),
                      };
                      const busts = (isContained: (relativePath: string) => boolean) => (at: string) => Option.exists(recording.root, (root) => isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));

                      port.on('message', ({ id, worker, env: stated, source, task }: WorkerRequest) => {
                          const toolsPromise: Promise<Option.Option<SourceTools>> =
                              source === undefined
                                  ? Promise.resolve(Option.none())
                                  : Option.match(recording.tools, {
                                        onSome: (tools) => Promise.resolve(Option.some(tools)),
                                        onNone: () =>
                                            Promise.all([import('node:fs'), import('node:module'), import('@nx/devkit/internal'), import('#/workspace/paths')]).then(([{ realpathSync, statSync }, { createRequire, registerHooks }, { hashObject }, { paths }]) => {
                                                const { cache } = createRequire(import.meta.url);
                                                registerHooks({
                                                    resolve: (specifier, context, nextResolve) => {
                                                        const resolved = nextResolve(specifier, context);
                                                        const fileUrl = Option.liftPredicate(resolved.url, (at) => resolved.format !== 'builtin' && at.startsWith('file:'));
                                                        const filePath = Option.flatMap(fileUrl, Option.liftThrowable(fileURLToPath)).pipe(Option.filter(busts(paths.isContained)));
                                                        const targetUrl = Option.map(filePath, (at) => {
                                                            const url = new URL(resolved.url);
                                                            const mtime = Option.liftThrowable((path: string) => statSync(path).mtimeMs)(at).pipe(Option.getOrElse(() => 0));
                                                            const isEntry = Option.contains(recording.entryUrl, `${url.origin}${url.pathname}`);
                                                            url.searchParams.set('evaluation', isEntry ? `${mtime}:${recording.envHash}` : `${mtime}`);
                                                            return url.href;
                                                        });
                                                        const finalUrl = Option.getOrElse(targetUrl, () => resolved.url);
                                                        recording.edges.push([finalUrl, specifier]);
                                                        Option.match(Option.fromUndefinedOr(context.parentURL).pipe(Option.filter(() => !specifier.startsWith('file://') && !isAbsolute(specifier))), {
                                                            onNone: Function.constVoid,
                                                            onSome: (parentUrl) => {
                                                                staticGraph.getOrInsertComputed(parentUrl, () => new Map()).set(finalUrl, specifier);
                                                            },
                                                        });
                                                        return Option.match(targetUrl, { onNone: () => resolved, onSome: (url) => ({ ...resolved, url }) });
                                                    },
                                                });
                                                const tools: SourceTools = { cache, hashObject, realpathSync, statSync, isContained: paths.isContained };
                                                recording.tools = Option.some(tools);
                                                return Option.some(tools);
                                            }),
                                    });

                          toolsPromise
                              .then((tools) => Promise.all([Promise.resolve(tools), ((): Promise<{ readonly handle: (task: Record.ReadonlyRecord<string, unknown>, edges: () => readonly ModuleEdge[]) => Reply | Promise<Reply> | Effect.Effect<Reply, Error> }> => import(worker))()] as const))
                              .then(([tools, { handle }]) => {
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
                                          const entryUrl = Option.some(pathToFileURL(current.entry).href);
                                          Object.assign(recording, {
                                              edges: [],
                                              envHash,
                                              entryUrl,
                                              root: Option.some(realpaths.getOrInsertComputed(current.workspaceRoot, () => active.realpathSync(current.workspaceRoot))),
                                          });
                                          Record.keys<string, unknown>(active.cache)
                                              .filter(busts(active.isContained))
                                              .filter((key) => {
                                                  const mtimeMs = Option.liftThrowable((at: string) => active.statSync(at).mtimeMs)(key).pipe(Option.getOrElse(() => -1));
                                                  const isEntry = key === current.entry;
                                                  const prior = cjsMtimes.get(key);
                                                  cjsMtimes.set(key, { mtimeMs, envHash });
                                                  return prior === undefined || prior.mtimeMs !== mtimeMs || (isEntry && prior.envHash !== envHash);
                                              })
                                              .forEach((key) => {
                                                  Reflect.deleteProperty(active.cache, key);
                                              });
                                          const entryUrls = [pathToFileURL(current.entry).href];
                                          return () => {
                                              const direct = [...new Map(recording.edges.filter(([url]) => !entryUrls.includes(url)))];
                                              const initialUrls = [...entryUrls, ...direct.map(([url]) => url)];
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
                                          loaded: Array.dedupe([...(answered.loaded ?? []), ...Array.getSomes(edges().map(([url]) => Option.liftThrowable(fileURLToPath)(url)))]),
                                      } satisfies WorkerResponse,
                                      [],
                                  );
                                  return null;
                              })
                              .finally(() => {
                                  recording.root = Option.none();
                                  recording.entryUrl = Option.none();
                              })
                              .catch((error: unknown) => {
                                  const fallback = Error.isError(error) ? new Error(error.message, { cause: error.stack }) : new Error(Formatter.format(error));
                                  Result.try(() => port.postMessage({ id, ok: false, error } satisfies WorkerResponse, [])).pipe(Result.orElse(() => Result.try(() => port.postMessage({ id, ok: false, error: fallback } satisfies WorkerResponse, []))));
                              });
                      });
                  },
              }),
          );
      }
    : Function.constVoid)();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Evaluator };
