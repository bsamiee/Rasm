import { once } from 'node:events';
import { realpathSync } from 'node:fs';
import { createRequire, registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { join, relative, sep } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { parentPort, Worker } from 'node:worker_threads';
import { Array, Cause, Context, Effect, Exit, Formatter, Function, Layer, ManagedRuntime, Option, Pool, Predicate, Record, Schema, Semaphore, Struct } from 'effect';
import { isContainedRelativePath, normalizePath } from 'nx/src/utils/path';

// --- [VALUES] --------------------------------------------------------------------------

const IDLE_STRATEGY: Pool.Strategy<Worker, never> = { run: () => Effect.void, onAcquire: () => Effect.void, reclaim: () => Effect.undefined };

// --- [TYPES] ---------------------------------------------------------------------------

class EvaluatorPool extends Context.Service<EvaluatorPool, Pool.Pool<Worker>>()('@rasm/nx/evaluate/EvaluatorPool') {}

const EvaluateError = Schema.Struct({ message: Schema.String, stack: Schema.optionalKey(Schema.String) });
const WorkerRequest = Schema.Struct({ module: Schema.String, env: Schema.Record(Schema.String, Schema.String), source: Schema.optionalKey(Schema.Struct({ workspaceRoot: Schema.String, entry: Schema.String })), task: Schema.Record(Schema.String, Schema.Unknown) });
const WorkerReply = Schema.Union([Schema.Struct({ ok: Schema.Literal(true), value: Schema.Unknown, loaded: Schema.Array(Schema.String) }), Schema.Struct({ ok: Schema.Literal(false), error: EvaluateError })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRequest = Schema.decodeUnknownSync(WorkerRequest);
const decodeReply = Schema.decodeUnknownOption(WorkerReply);
const toEvaluateError = (cause: unknown): typeof EvaluateError.Type => (Error.isError(cause) ? { message: cause.message, ...(cause.stack !== undefined && { stack: cause.stack }) } : { message: Formatter.format(cause) });

const spawnWorker = Effect.acquireDisposable(
    Effect.sync(() => {
        const worker = new Worker(new URL(import.meta.url), { env: { ...process.env, NODE_OPTIONS: [...Array.fromNullishOr(process.env['NODE_OPTIONS']), '--disable-warning=ExperimentalWarning'].join(' ') } });
        worker.on('error', Function.constVoid);
        worker.unref();
        return worker;
    }),
);

const poolRuntime = Pool.makeWithStrategy({ acquire: spawnWorker, min: 0, max: availableParallelism(), strategy: IDLE_STRATEGY }).pipe(Layer.effect(EvaluatorPool), ManagedRuntime.make);

const nextEvent = (worker: Worker, subject: string, event: 'message' | 'exit') => Effect.tryPromise({ try: (signal): Promise<readonly unknown[]> => once(worker, event, { signal }), catch: (cause) => new Cause.UnknownError(cause, subject) });

const send = (pool: Pool.Pool<Worker>, request: typeof WorkerRequest.Type, subject: string): Effect.Effect<typeof WorkerReply.Type, Cause.UnknownError> =>
    Pool.use(pool, (worker) =>
        worker.threadId === -1
            ? Effect.as(Pool.invalidate(pool, worker), Option.none<typeof WorkerReply.Type>())
            : Effect.raceAllFirst([
                  nextEvent(worker, subject, 'message'),
                  Effect.flatMap(nextEvent(worker, subject, 'exit'), ([code]) => new Cause.UnknownError(code, `${subject}: worker exited with code ${Formatter.format(code)}`)),
                  Effect.andThen(
                      Effect.sync(() => {
                          worker.ref();
                          worker.postMessage(request, []);
                      }),
                      Effect.never,
                  ),
              ]).pipe(
                  Effect.flatMap(([raw]) => Effect.fromOption(decodeReply(raw), () => new Cause.UnknownError(raw, subject))),
                  Effect.onExit((exit) => (Exit.isSuccess(exit) ? Effect.sync(() => worker.unref()) : Pool.invalidate(pool, worker))),
                  Effect.asSome,
              ),
    ).pipe(Effect.flatMap(Option.match({ onNone: () => send(pool, request, subject), onSome: Effect.succeed })));

const evaluate = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(spec: { readonly module: string; readonly reply: S; readonly task?: Record.ReadonlyRecord<string, unknown>; readonly source?: { readonly workspaceRoot: string; readonly file: string } }) {
    const { module, reply, task = {}, source } = spec;
    const subject = source?.file ?? module;
    const request = { module, env: Record.filter(process.env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) };
    const pool = Context.get(yield* poolRuntime.contextEffect, EvaluatorPool);
    const answer = yield* send(pool, request, subject);
    const response = yield* answer.ok ? Effect.succeed(answer) : new Cause.UnknownError(Object.assign(new Error(answer.error.message), answer.error), subject);
    return {
        ...(yield* Schema.decodeUnknownEffect(reply)(response.value)),
        loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...response.loaded.map((path) => normalizePath(relative(source.workspaceRoot, path)) || '.')]).filter((rel) => isContainedRelativePath(rel) && !rel.split('/').includes('node_modules')),
    };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Option.fromNullishOr(import.meta.main ? parentPort : null).pipe(
    Option.match({
        onNone: Function.constVoid,
        onSome: (port) => {
            const evaluation = { root: Option.none<string>(), count: 0, loaded: new Set<string>() };
            const serial = Semaphore.makeUnsafe(1);
            const isWorkspaceFile = (path: string) => Option.exists(evaluation.root, (root) => isContainedRelativePath(relative(root, path)) && !path.split(sep).includes('.pnpm'));
            const { cache } = createRequire(import.meta.url);
            registerHooks({
                resolve: (specifier, context, nextResolve) => {
                    const resolved = nextResolve(specifier, context);
                    return Option.liftPredicate(resolved.url, (url) => url.startsWith('file:')).pipe(
                        Option.flatMap(Option.liftThrowable(fileURLToPath)),
                        Option.filter(isWorkspaceFile),
                        Option.match({
                            onNone: () => resolved,
                            onSome: (path) => {
                                evaluation.loaded.add(path);
                                const url = new URL(resolved.url);
                                url.searchParams.set('evaluation', `${evaluation.count}`);
                                return { ...resolved, url: url.href };
                            },
                        }),
                    );
                },
            });
            const run = Effect.fnUntraced(function* ({ module, env, source, task }: typeof WorkerRequest.Type) {
                type Reply = Record.ReadonlyRecord<string, unknown>;
                const loadedModule = yield* Effect.tryPromise({ try: (): Promise<Reply> => import(module), catch: toEvaluateError });
                const handle = yield* Effect.fromOption(
                    Array.findFirst(Record.values(loadedModule), (value): value is (input: Reply) => Reply | Promise<Reply> | Effect.Effect<Reply, Error> => Predicate.isFunction(value)),
                    () => ({ message: `${module} exports no function` }),
                );
                Record.keys<string, unknown>(process.env).forEach((key) => {
                    Reflect.deleteProperty(process.env, key);
                });
                Object.assign(process.env, env);
                evaluation.root = Option.map(Option.fromUndefinedOr(source), ({ workspaceRoot }) => realpathSync(workspaceRoot));
                evaluation.count += 1;
                evaluation.loaded.clear();
                Record.keys<string, unknown>(cache)
                    .filter(isWorkspaceFile)
                    .forEach((key) => {
                        Reflect.deleteProperty(cache, key);
                    });
                const response = handle({ ...source, ...task });
                const answered = yield* Effect.isEffect(response) ? Effect.mapError(response, toEvaluateError) : Effect.tryPromise({ try: () => Promise.resolve(response), catch: toEvaluateError });
                const reportedFiles = Predicate.hasProperty(answered, 'loaded') && Array.isArray(answered.loaded) ? answered.loaded.filter(Predicate.isString) : [];
                return { value: Struct.omit(answered, ['loaded']), loaded: Array.dedupe([...reportedFiles, ...evaluation.loaded]) };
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
                    Effect.flatMap(({ value, loaded }) => Effect.try({ try: () => port.postMessage({ ok: true, value, loaded }), catch: toEvaluateError })),
                    Effect.catchDefect((defect) => Effect.fail(toEvaluateError(defect))),
                    Effect.catch((error) => Effect.sync(() => port.postMessage({ ok: false, error }))),
                    serial.withPermits(1),
                    Effect.runFork,
                );
            });
        },
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
