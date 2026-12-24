import { realpathSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { join, relative, sep, win32 } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { parentPort, Worker } from 'node:worker_threads';
import { Array, Cause, Context, Effect, Exit, Formatter, Function, Layer, ManagedRuntime, Number, Option, Pool, Predicate, Record, Result, Schema, Semaphore, Struct, UndefinedOr } from 'effect';
import { isContainedRelativePath, normalizePath } from 'nx/src/utils/path';

// --- [VALUES] --------------------------------------------------------------------------

const POOL_MAX = Number.clamp(availableParallelism(), { minimum: 2, maximum: 4 });
const IDLE_STRATEGY: Pool.Strategy<Worker, never> = { run: () => Effect.void, onAcquire: () => Effect.void, reclaim: () => Effect.undefined };

// --- [TYPES] ---------------------------------------------------------------------------

class EvaluatorPool extends Context.Service<EvaluatorPool, Pool.Pool<Worker>>()('@rasm/nx/evaluate/EvaluatorPool') {}

const EvaluateError = Schema.Struct({ message: Schema.String, stack: Schema.optionalKey(Schema.String) });
const WorkerRequest = Schema.Struct({ worker: Schema.String, env: Schema.Record(Schema.String, Schema.String), source: Schema.optionalKey(Schema.Struct({ workspaceRoot: Schema.String, entry: Schema.String })), task: Schema.Record(Schema.String, Schema.Unknown) });
const WorkerReply = Schema.Union([Schema.Struct({ ok: Schema.Literal(true), value: Schema.Unknown, loaded: Schema.Array(Schema.String) }), Schema.Struct({ ok: Schema.Literal(false), error: EvaluateError })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRequest = Schema.decodeUnknownSync(WorkerRequest);
const decodeReply = Schema.decodeUnknownOption(WorkerReply);
const isContained = (rel: string): boolean => win32.parse(rel).root === '' && isContainedRelativePath(rel);
const toEvaluateError = (cause: unknown): typeof EvaluateError.Type => (Error.isError(cause) ? { message: cause.message, ...(cause.stack !== undefined && { stack: cause.stack }) } : { message: Formatter.format(cause) });

const spawnWorker = Effect.acquireRelease(
    Effect.sync(() => {
        const worker = new Worker(new URL(import.meta.url), { env: { ...process.env, NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning', '--experimental-import-meta-resolve'].join(' ') } });
        worker.on('error', Function.constVoid);
        worker.unref();
        return worker;
    }),
    (worker) => Effect.promise(() => worker.terminate()).pipe(Effect.asVoid),
);

const pooled = Pool.makeWithStrategy({ acquire: spawnWorker, min: 0, max: POOL_MAX, strategy: IDLE_STRATEGY }).pipe(Layer.effect(EvaluatorPool), ManagedRuntime.make);

const send = (pool: Pool.Pool<Worker>, request: typeof WorkerRequest.Type, subject: string): Effect.Effect<typeof WorkerReply.Type, Cause.UnknownError> =>
    Pool.use(
        pool,
        Effect.fnUntraced(function* (worker) {
            return yield* worker.threadId === -1
                ? Pool.invalidate(pool, worker).pipe(Effect.andThen(Effect.fail('dead' as const)))
                : Effect.callback<typeof WorkerReply.Type, Cause.UnknownError>((resume) => {
                      const off = () => {
                          worker.off('message', onMessage);
                          worker.off('error', onError);
                          worker.off('exit', onExit);
                      };
                      const finish = (outcome: Effect.Effect<typeof WorkerReply.Type, Cause.UnknownError>) => {
                          off();
                          resume(outcome);
                      };
                      const onMessage = (raw: unknown) => finish(decodeReply(raw).pipe(Effect.fromOption(() => new Cause.UnknownError(raw, subject))));
                      const onError = (cause: unknown) => finish(new Cause.UnknownError(cause, subject).pipe(Effect.fail));
                      const onExit = (code: number) => finish(new Cause.UnknownError(new Error(`Worker exited with code ${code}`), subject).pipe(Effect.fail));
                      worker.ref();
                      worker.once('message', onMessage);
                      worker.once('error', onError);
                      worker.once('exit', onExit);
                      worker.postMessage(request, []);
                      return Effect.sync(off);
                  }).pipe(Effect.onExit((exit) => (Exit.isSuccess(exit) ? Effect.sync(() => worker.unref()) : Pool.invalidate(pool, worker))));
        }),
    ).pipe(
        Effect.catchIf(
            (error): error is 'dead' => error === 'dead',
            () => send(pool, request, subject),
        ),
    );

const evaluate = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(spec: { readonly worker: string; readonly reply: S; readonly task?: Record.ReadonlyRecord<string, unknown>; readonly source?: { readonly workspaceRoot: string; readonly file: string } }) {
    const { worker, reply, task = {}, source } = spec;
    const subject = source?.file ?? worker;
    const request = { worker, env: Record.filter(process.env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) };
    const pool = Context.get(yield* pooled.contextEffect, EvaluatorPool);
    const answer = yield* send(pool, request, subject).pipe(
        Effect.filterOrFail(
            (outcome): outcome is Extract<typeof WorkerReply.Type, { readonly ok: true }> => outcome.ok,
            (outcome) => new Cause.UnknownError(outcome.ok ? outcome : Object.assign(new Error(outcome.error.message), outcome.error.stack === undefined ? {} : { stack: outcome.error.stack }), subject),
        ),
    );
    return {
        ...(yield* Schema.decodeUnknownEffect(reply)(answer.value)),
        loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => normalizePath(relative(source.workspaceRoot, at)) || '.')]).filter((rel) => isContained(rel) && !rel.split('/').includes('node_modules')),
    };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Option.filter(Option.fromNullishOr(parentPort), () => import.meta.main).pipe(
    Option.match({
        onNone: Function.constVoid,
        onSome: (port) => {
            const evaluation = { root: Option.none<string>(), count: 0, loaded: new Set<string>() };
            const serial = Semaphore.makeUnsafe(1);
            const isHeld = (at: string) => Option.exists(evaluation.root, (root) => isContained(relative(root, at)) && !at.split(sep).includes('.pnpm'));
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
            const run = Effect.fnUntraced(function* ({ worker, env, source, task }: typeof WorkerRequest.Type) {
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
                ).pipe(Effect.catchDefect((defect) => Effect.fail(toEvaluateError(defect))));
                const stated = Predicate.hasProperty(answered, 'loaded') && Array.isArray(answered.loaded) ? answered.loaded.filter(Predicate.isString) : [];
                return { value: Struct.omit(answered, ['loaded']), loaded: Array.dedupe([...stated, ...evaluation.loaded]) };
            });
            port.on('message', (raw: unknown) => {
                Effect.try({ try: () => decodeRequest(raw), catch: toEvaluateError }).pipe(
                    Effect.flatMap(run),
                    Effect.ensuring(
                        Effect.sync(() => {
                            evaluation.root = Option.none();
                            evaluation.loaded.clear();
                        }),
                    ),
                    Effect.match({ onSuccess: ({ value, loaded }) => ({ ok: true as const, value, loaded }), onFailure: (error) => ({ ok: false as const, error }) }),
                    Effect.tap((reply) => Effect.sync(() => Result.match(Result.try({ try: () => port.postMessage(reply), catch: toEvaluateError }), { onSuccess: Function.constVoid, onFailure: (error) => port.postMessage({ ok: false as const, error }) }))),
                    serial.withPermits(1),
                    Effect.runFork,
                );
            });
        },
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
