import { realpathSync, statSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { isAbsolute, join, relative, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parentPort, Worker } from 'node:worker_threads';
import { hashObject } from '@nx/devkit/internal';
import { Array, Cache, Cause, Duration, Effect, Filter, Formatter, Layer, LayerRef, Number, Option, Predicate, Record, Result, Schema, Scope, Struct, UndefinedOr } from 'effect';
import { Rpc, RpcClient, RpcGroup, RpcServer } from 'effect/rpc';
import { Reach } from '#/reach';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_GRAPH_ENTRIES = 512;
const POOL_MAX = Number.clamp(availableParallelism(), { minimum: 2, maximum: 8 });
const POOL_IDLE = Duration.millis(500);

// --- [TYPES] ---------------------------------------------------------------------------

const EvaluateError = Schema.Struct({ message: Schema.String, stack: Schema.optionalKey(Schema.String) });
const EvaluateRpc = RpcGroup.make(
    Rpc.make('Evaluate', {
        payload: { worker: Schema.String, env: Schema.Record(Schema.String, Schema.String), source: Schema.optionalKey(Schema.Struct({ workspaceRoot: Schema.String, entry: Schema.String })), task: Schema.Record(Schema.String, Schema.Unknown) },
        success: Schema.Struct({ value: Schema.Unknown, loaded: Schema.Array(Schema.String) }),
        error: EvaluateError,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const toEvaluateError = (cause: unknown): typeof EvaluateError.Type => (Error.isError(cause) ? { message: cause.message, ...(cause.stack !== undefined && { stack: cause.stack }) } : { message: Formatter.format(cause) });

const evaluate = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(spec: { readonly worker: string; readonly reply: S; readonly task?: Record.ReadonlyRecord<string, unknown>; readonly fresh?: boolean; readonly source?: { readonly workspaceRoot: string; readonly file: string } }) {
    const { worker, reply, task = {}, fresh = false, source } = spec;
    const payload = { worker, env: Record.filter(process.env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) };
    const call = RpcClient.make(EvaluateRpc).pipe(
        Effect.flatMap((client) => client.Evaluate(payload)),
        Effect.mapError((error) => new Cause.UnknownError(Predicate.isObject(error) && 'message' in error && Predicate.isString(error.message) ? Object.assign(new Error(error.message), 'stack' in error && Predicate.isString(error.stack) ? { stack: error.stack } : {}) : error, source?.file ?? worker)),
        Effect.scoped,
    );
    const answer = yield* Effect.provide(call, fresh ? poolLayer(true) : pooled.get);
    return { ...(yield* Schema.decodeUnknownEffect(reply)(answer.value)), loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => NxWorkspace.relativize(source.workspaceRoot, at))]).filter(NxWorkspace.isWorkspacePath) };
});

const runWorker = Effect.fnUntraced(function* () {
    const staticGraph = new Map<string, Map<string, string>>();
    const cjsMtimes = new Map<string, { readonly mtimeMs: number; readonly envHash: string }>();
    const realpaths = yield* Cache.make({ capacity: MAX_GRAPH_ENTRIES, lookup: (root: string) => Effect.sync(() => realpathSync(root)) });
    const recording: { edges: (readonly [string, string])[]; source: Option.Option<{ readonly entry: string; readonly envHash: string; readonly root: string }> } = { edges: [], source: Option.none() };
    const busts = (at: string) => Option.exists(recording.source, ({ root }) => NxWorkspace.isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));
    const { cache } = createRequire(import.meta.url);
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            const targetUrl = Option.liftPredicate(resolved.url, (at) => resolved.format !== 'builtin' && at.startsWith('file:')).pipe(
                Option.flatMap(Option.liftThrowable(fileURLToPath)),
                Option.filter(busts),
                Option.map((at) => {
                    const url = new URL(resolved.url);
                    const mtime = Option.getOrElse(Option.liftThrowable((path: string) => statSync(path).mtimeMs)(at), () => 0);
                    url.searchParams.set('evaluation', Option.match(recording.source, { onNone: () => `${mtime}`, onSome: ({ entry, envHash }) => (entry === at ? `${mtime}:${envHash}` : `${mtime}`) }));
                    return url.href;
                }),
            );
            const finalUrl = Option.getOrElse(targetUrl, () => resolved.url);
            recording.edges.push([finalUrl, specifier]);
            (specifier.startsWith('file://') || isAbsolute(specifier) ? [] : Array.fromNullishOr(context.parentURL)).forEach((parentUrl) => {
                (staticGraph.size >= MAX_GRAPH_ENTRIES && !staticGraph.has(parentUrl) ? [staticGraph] : []).forEach((g) => g.clear());
                staticGraph.getOrInsertComputed(parentUrl, () => new Map()).set(finalUrl, specifier);
            });
            return Option.match(targetUrl, { onNone: () => resolved, onSome: (url) => ({ ...resolved, url }) });
        },
    });
    const handlers = EvaluateRpc.toLayer({
        Evaluate: Effect.fnUntraced(function* ({ worker, env, source, task }) {
            type Reply = Record.ReadonlyRecord<string, unknown>;
            const loadedModule = yield* Effect.tryPromise({ try: (): Promise<{ readonly handle?: (input: Reply, getEdges: () => readonly (readonly [string, string])[]) => Reply | Promise<Reply> | Effect.Effect<Reply, Error> }> => import(worker), catch: toEvaluateError });
            const handle = yield* UndefinedOr.match(loadedModule.handle, { onUndefined: () => Effect.fail({ message: `${worker} exports no handle function` }), onDefined: Effect.succeed });
            Record.keys<string, unknown>(process.env).forEach((key) => {
                Reflect.deleteProperty(process.env, key);
            });
            Object.assign(process.env, env);
            recording.edges = [];
            const edges = yield* UndefinedOr.match(source, {
                onUndefined: () => Effect.succeed(() => Array.empty<readonly [string, string]>()),
                onDefined: Effect.fnUntraced(function* (current) {
                    const envHash = hashObject(env);
                    const entry = Option.getOrElse(Option.liftThrowable((p: string) => realpathSync(p))(current.entry), () => current.entry);
                    recording.source = Option.some({ entry, envHash, root: yield* Cache.get(realpaths, current.workspaceRoot) });
                    (cjsMtimes.size >= MAX_GRAPH_ENTRIES ? [cjsMtimes] : []).forEach((m) => m.clear());
                    Record.keys<string, unknown>(cache)
                        .filter(busts)
                        .filter((key) => {
                            const mtimeMs = Option.getOrElse(Option.liftThrowable((at: string) => statSync(at).mtimeMs)(key), () => -1);
                            const prior = cjsMtimes.get(key);
                            cjsMtimes.set(key, { mtimeMs, envHash });
                            return prior === undefined || prior.mtimeMs !== mtimeMs || (key === entry && prior.envHash !== envHash);
                        })
                        .forEach((key) => {
                            Reflect.deleteProperty(cache, key);
                        });
                    const entryUrl = pathToFileURL(entry).href;
                    return () => {
                        const direct = [...new Map(recording.edges.filter(([url]) => url !== entryUrl))];
                        const reachable = Reach.from([entryUrl, ...direct.map(([url]) => url)], (url) => staticGraph.get(url)?.keys() ?? []);
                        return [...new Map([...direct, ...reachable.flatMap((url) => [...(staticGraph.get(url)?.entries() ?? [])])])];
                    };
                }),
            });
            const answered = yield* Effect.suspend((): Effect.Effect<Reply, typeof EvaluateError.Type> =>
                Result.match(Result.try({ try: () => handle({ ...source, ...task }, edges), catch: toEvaluateError }), { onFailure: Effect.fail, onSuccess: (out) => (Effect.isEffect(out) ? Effect.mapError(out, toEvaluateError) : Effect.tryPromise({ try: () => Promise.resolve(out), catch: toEvaluateError })) }),
            ).pipe(
                Effect.catchDefect((defect) => Effect.fail(toEvaluateError(defect))),
                Effect.ensuring(
                    Effect.sync(() => {
                        recording.source = Option.none();
                    }),
                ),
            );
            const extra = Predicate.hasProperty(answered, 'loaded') && Array.isArray(answered.loaded) ? answered.loaded.filter(Predicate.isString) : Array.empty<string>();
            return {
                value: Struct.omit(answered, ['loaded']),
                loaded: Array.dedupe([
                    ...extra,
                    ...Array.filterMap(
                        edges(),
                        Filter.fromPredicateOption(([url]) => Option.liftThrowable(fileURLToPath)(url)),
                    ),
                ]),
            };
        }),
    });
    const runner = yield* Effect.promise(() => import('@effect/platform-node/NodeWorkerRunner'));
    return yield* RpcServer.make(EvaluateRpc, { concurrency: 1 }).pipe(Effect.provide([handlers, RpcServer.layerProtocolWorkerRunner.pipe(Layer.provide(runner.layer))]));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const poolLayer = (fresh: boolean) => {
    const options = { env: { ...process.env, NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning', '--experimental-import-meta-resolve'].join(' ') } };
    return RpcClient.layerProtocolWorker(fresh ? { size: 1, concurrency: 1 } : { minSize: 0, maxSize: POOL_MAX, concurrency: 1, timeToLive: POOL_IDLE }).pipe(
        Layer.provide(Layer.unwrap(Effect.promise(() => import('@effect/platform-node/NodeWorker')).pipe(Effect.map(({ layer }) => layer(() => new Worker(new URL(import.meta.url), options)))))),
    );
};
const pooled = LayerRef.make(poolLayer(false), { idleTimeToLive: POOL_IDLE }).pipe(Scope.provide(Scope.makeUnsafe()), Effect.runSync);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[runWorker]
    .filter(() => import.meta.main && parentPort !== null)
    .forEach((start) => {
        Effect.runFork(start());
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
