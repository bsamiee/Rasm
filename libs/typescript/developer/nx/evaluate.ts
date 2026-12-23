import { realpathSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { join, relative, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { parentPort, Worker } from 'node:worker_threads';
import { Array, Cause, Duration, Effect, Formatter, Layer, LayerRef, Number, Option, Predicate, Record, Result, Schema, Scope, Struct, UndefinedOr } from 'effect';
import { Rpc, RpcClient, RpcGroup, RpcServer } from 'effect/rpc';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const POOL_IDLE = Duration.millis(500);
const POOL_MAX = Number.clamp(availableParallelism(), { minimum: 2, maximum: 4 });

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

const evaluate = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(spec: { readonly worker: string; readonly reply: S; readonly task?: Record.ReadonlyRecord<string, unknown>; readonly source?: { readonly workspaceRoot: string; readonly file: string } }) {
    const { worker, reply, task = {}, source } = spec;
    const payload = { worker, env: Record.filter(process.env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) };
    const call = RpcClient.make(EvaluateRpc).pipe(
        Effect.flatMap((client) => client.Evaluate(payload)),
        Effect.mapError((error) => new Cause.UnknownError(Predicate.isObject(error) && 'message' in error && Predicate.isString(error.message) ? Object.assign(new Error(error.message), 'stack' in error && Predicate.isString(error.stack) ? { stack: error.stack } : {}) : error, source?.file ?? worker)),
        Effect.scoped,
    );
    const answer = yield* Effect.provide(call, pooled.get);
    return { ...(yield* Schema.decodeUnknownEffect(reply)(answer.value)), loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => NxWorkspace.relativize(source.workspaceRoot, at))]).filter(NxWorkspace.isWorkspacePath) };
});

const runWorker = Effect.fnUntraced(function* () {
    const evaluation = { root: Option.none<string>(), count: 0, loaded: new Set<string>() };
    const isHeld = (at: string) => Option.exists(evaluation.root, (root) => NxWorkspace.isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));
    const { cache } = createRequire(import.meta.url);
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            return Option.liftPredicate(resolved.url, (at) => at.startsWith('file:')).pipe(
                Option.flatMap(Option.liftThrowable(fileURLToPath)),
                Option.filter(isHeld),
                Option.match({
                    onNone: () => resolved,
                    onSome: (at) => {
                        evaluation.loaded.add(at);
                        const url = new URL(resolved.url);
                        url.searchParams.set('evaluation', `${evaluation.count}`);
                        return { ...resolved, url: url.href };
                    },
                }),
            );
        },
    });
    const handlers = EvaluateRpc.toLayer({
        Evaluate: Effect.fnUntraced(function* ({ worker, env, source, task }) {
            type Reply = Record.ReadonlyRecord<string, unknown>;
            const loadedModule = yield* Effect.tryPromise({ try: (): Promise<{ readonly handle?: (input: Reply) => Reply | Promise<Reply> | Effect.Effect<Reply, Error> }> => import(worker), catch: toEvaluateError });
            const handle = yield* UndefinedOr.match(loadedModule.handle, { onUndefined: () => Effect.fail({ message: `${worker} exports no handle function` }), onDefined: Effect.succeed });
            Record.keys<string, unknown>(process.env).forEach((key) => {
                Reflect.deleteProperty(process.env, key);
            });
            Object.assign(process.env, env);
            evaluation.root = Option.map(Option.fromUndefinedOr(source), ({ workspaceRoot }) => realpathSync(workspaceRoot));
            evaluation.count += 1;
            evaluation.loaded.clear();
            Record.keys<string, unknown>(cache)
                .filter(isHeld)
                .forEach((key) => {
                    Reflect.deleteProperty(cache, key);
                });
            const answered = yield* Effect.suspend((): Effect.Effect<Reply, typeof EvaluateError.Type> =>
                Result.match(Result.try({ try: () => handle({ ...source, ...task }), catch: toEvaluateError }), { onFailure: Effect.fail, onSuccess: (out) => (Effect.isEffect(out) ? Effect.mapError(out, toEvaluateError) : Effect.tryPromise({ try: () => Promise.resolve(out), catch: toEvaluateError })) }),
            ).pipe(
                Effect.catchDefect((defect) => Effect.fail(toEvaluateError(defect))),
                Effect.ensuring(
                    Effect.sync(() => {
                        evaluation.root = Option.none();
                    }),
                ),
            );
            const stated = Predicate.hasProperty(answered, 'loaded') && Array.isArray(answered.loaded) ? answered.loaded.filter(Predicate.isString) : [];
            return { value: Struct.omit(answered, ['loaded']), loaded: Array.dedupe([...stated, ...evaluation.loaded]) };
        }),
    });
    const runner = yield* Effect.promise(() => import('@effect/platform-node/NodeWorkerRunner'));
    return yield* RpcServer.make(EvaluateRpc, { concurrency: 1 }).pipe(Effect.provide([handlers, RpcServer.layerProtocolWorkerRunner.pipe(Layer.provide(runner.layer))]));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const options = { env: { ...process.env, NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning', '--experimental-import-meta-resolve'].join(' ') } };
const pooled = RpcClient.layerProtocolWorker({ minSize: 0, maxSize: POOL_MAX, concurrency: 1, timeToLive: POOL_IDLE }).pipe(
    Layer.provide(Layer.unwrap(Effect.promise(() => import('@effect/platform-node/NodeWorker')).pipe(Effect.map(({ layer }) => layer(() => new Worker(new URL(import.meta.url), options)))))),
    (layer) => LayerRef.make(layer, { idleTimeToLive: POOL_IDLE }),
    Scope.provide(Scope.makeUnsafe()),
    Effect.runSync,
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[runWorker]
    .filter(() => import.meta.main && parentPort !== null)
    .forEach((start) => {
        Effect.runFork(start());
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
