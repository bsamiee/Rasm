import { layer as cloudflareTracer } from '@effect/platform-cloudflare/CloudflareTracer';
import { ATTR_FAAS_CRON, ATTR_FAAS_INVOCATION_START_TIME, ATTR_FAAS_TRIGGER, ATTR_MESSAGING_DESTINATION_NAME, ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_TYPE, FAAS_TRIGGER_VALUE_TIMER, MESSAGING_OPERATION_TYPE_VALUE_PROCESS } from '@opentelemetry/semantic-conventions/incubating';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Cause, Clock, ConfigProvider, Context, DateTime, Duration, Effect, Exit, Function, Layer, Option, Predicate, type Record, Scheduler, Schema, Scope, Stream } from 'effect';
import { FetchHttpClient, HttpEffect, HttpMiddleware, HttpRouter, HttpServer, HttpServerError, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { KeyValueStore } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

interface Handlers<R, AF, EF, HE, HGE, ES, EQ, S extends Schema.Decoder<unknown, R>, ET, EE> {
    readonly fetch?: Layer.Layer<AF, EF, R | Env | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Requires', R | Execution | Env> | HttpRouter.Request<'GlobalRequires', R | Execution | Env> | HttpRouter.Request<'Error', HE> | HttpRouter.Request<'GlobalError', HGE>>;
    readonly fetchMiddleware?: <E, RReq>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, RReq>) => Effect.Effect<HttpServerResponse.HttpServerResponse, E, RReq>;
    readonly disableLogger?: boolean;
    readonly passThroughOnException?: boolean;
    readonly scheduled?: (controller: ScheduledController) => Effect.Effect<unknown, ES, R | Execution | Env | Scope.Scope>;
    readonly queue?: {
        readonly schema: S;
        readonly work: (body: S['Type'], delivery: Pick<Message, 'id' | 'attempts' | 'timestamp'> & { readonly queue: string; readonly retry: (options?: QueueRetryOptions) => void; readonly ack: () => void }) => Effect.Effect<unknown, EQ, R | Execution | Env | Scope.Scope>;
        readonly concurrency?: number;
        readonly onDecodeError?: (error: Schema.SchemaError, message: Message) => Effect.Effect<void, EQ, R | Execution | Env | Scope.Scope>;
    };
    readonly tail?: (events: readonly TraceItem[]) => Effect.Effect<unknown, ET, R | Execution | Env | Scope.Scope>;
    readonly email?: (message: ForwardableEmailMessage) => Effect.Effect<unknown, EE, R | Execution | Env | Scope.Scope>;
    readonly flushTimeout?: Duration.Input;
}
interface InitAttempt<R, E> {
    readonly startedAt: bigint;
    exit?: Exit.Exit<Context.Context<R>, E>;
    scope?: Scope.Closeable;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SYNC_SCHEDULER = new Scheduler.MixedScheduler('sync');
const INIT_POLL_MS = Duration.toMillis(Duration.millis(20));
const INIT_STALE_NS = Duration.toNanosUnsafe(Duration.seconds(15));
const configProviders = new WeakMap<object, ConfigProvider.ConfigProvider>();
const responseResolvers = new WeakMap<HttpServerRequest.HttpServerRequest, (response: Response) => void>();

// --- [SERVICES] ------------------------------------------------------------------------

class Execution extends Context.Service<Execution, ExecutionContext>()('@rasm/web-hosting/cloudflare/worker/Execution') {}

class Env extends Context.Service<Env, Cloudflare.Env>()('@rasm/web-hosting/cloudflare/worker/Env') {}

class Pending extends Context.Service<Pending, Set<Promise<unknown>>>()('@rasm/web-hosting/cloudflare/worker/Pending') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONFIG]

const isSecretsStore = (value: unknown): value is { readonly get: () => Promise<string> } =>
    Predicate.isObject(value) && Predicate.hasProperty(value, 'get') && Predicate.isFunction(value.get) && value.get.length === 0 && !('put' in value) && !('head' in value) && !('delete' in value) && !('list' in value) && !('idFromName' in value) && !('create' in value);
const isPlainJsonValue = (value: unknown): boolean => Predicate.isNumber(value) || Predicate.isBoolean(value) || value === null || globalThis.Array.isArray(value) || (Predicate.isObject(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null));
const buildEnvConfigProvider = (source: Cloudflare.Env): ConfigProvider.ConfigProvider => {
    const stringEnv: Record<string, string> = {};
    const jsonEnv: Record<string, unknown> = {};
    const secretBindings = new Map<string, { readonly get: () => Promise<string> }>();
    for (const [key, value] of Object.entries(source)) {
        if (Predicate.isString(value)) {
            stringEnv[key] = value;
        } else if (isSecretsStore(value)) {
            secretBindings.set(key, value);
        } else if (isPlainJsonValue(value)) {
            jsonEnv[key] = value;
            if (Predicate.isObject(value) || globalThis.Array.isArray(value)) {
                stringEnv[key] = JSON.stringify(value);
            }
        }
    }
    const base = ConfigProvider.fromEnvRecord(stringEnv).pipe(ConfigProvider.orElse(ConfigProvider.fromUnknown(jsonEnv)));
    if (secretBindings.size === 0) {
        return base;
    }
    const secretsProvider = ConfigProvider.make((path) => {
        const key = path.map(String).join('_');
        const binding = secretBindings.get(key);
        if (binding === undefined) {
            return Effect.undefined;
        }
        return Effect.tryPromise({
            try: () => binding.get(),
            catch: (cause) => new ConfigProvider.SourceError({ message: `Failed to read Secrets Store binding ${key}`, cause }),
        }).pipe(Effect.map((value) => ConfigProvider.makeValue(value)));
    });
    return ConfigProvider.orElse(base, secretsProvider);
};
const envConfigProvider = (source: Cloudflare.Env): ConfigProvider.ConfigProvider => configProviders.getOrInsertComputed(source, buildEnvConfigProvider);

// --- [KV]

const kvError = (method: string, key?: string) => (cause: unknown) =>
    new KeyValueStore.KeyValueStoreError({
        method,
        message: `KV ${method}${key === undefined ? '' : `(${key})`} failed`,
        ...(key === undefined ? {} : { key }),
        cause,
    });
const kvLayer = (kv: KVNamespace) => {
    const listKeys = Stream.paginate<string | undefined, string, KeyValueStore.KeyValueStoreError>(undefined, (cursor) =>
        Effect.tryPromise({
            try: () => kv.list(cursor === undefined ? undefined : { cursor }),
            catch: kvError('keys'),
        }).pipe(Effect.map((page) => [page.keys.map(({ name }) => name), page.list_complete ? Option.none() : Option.some(page.cursor)] as const)),
    ).pipe(Stream.runCollect);
    return Layer.succeed(
        KeyValueStore.KeyValueStore,
        KeyValueStore.make({
            get: (key) => Effect.tryPromise({ try: () => kv.get(key, 'text'), catch: kvError('get', key) }).pipe(Effect.map((value) => value ?? undefined)),
            getUint8Array: (key) => Effect.tryPromise({ try: () => kv.get(key, 'arrayBuffer'), catch: kvError('getUint8Array', key) }).pipe(Effect.map((value) => (value === null ? undefined : new Uint8Array(value)))),
            set: (key, value) => Effect.tryPromise({ try: () => kv.put(key, value), catch: kvError('set', key) }),
            remove: (key) => Effect.tryPromise({ try: () => kv.delete(key), catch: kvError('remove', key) }),
            keys: listKeys,
            size: Effect.map(listKeys, (keys) => keys.length),
            clear: Effect.flatMap(
                listKeys,
                Effect.forEach((key) => Effect.tryPromise({ try: () => kv.delete(key), catch: kvError('clear', key) }), { concurrency: 10, discard: true }),
            ),
        }),
    );
};

// --- [LIFECYCLE]

const drainPending = (pending: Set<Promise<unknown>>): Promise<void> => {
    if (pending.size === 0) {
        return Promise.resolve();
    }
    const batch = [...pending];
    pending.clear();
    return Promise.allSettled(batch).then(() => drainPending(pending));
};
const waitUntil = Effect.fnUntraced(function* <A, E, R = never>(effect: Effect.Effect<A, E, R | Execution | Scope.Scope>) {
    const services = yield* Effect.context<Exclude<R, Scope.Scope> | Execution>();
    const execution = Context.get(services, Execution);
    const pending = Context.getOrUndefined(services, Pending);
    const task = effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }), Effect.runPromiseWith(services));
    pending?.add(task);
    execution.waitUntil(task);
});
const telemetry = (options?: Omit<Parameters<typeof OtlpTelemetry.layerFromConfig>[0], 'runtimeMetrics'>) => OtlpTelemetry.layerFromConfig({ ...options, runtimeMetrics: false }).pipe(Layer.provideMerge(Layer.merge(cloudflareTracer, FetchHttpClient.layer)));
const createIsolateInitializer = <R, E>(layer: Layer.Layer<R, E, Env>) => {
    const schedulerContext = Context.make(Scheduler.Scheduler, SYNC_SCHEDULER);
    const clock = Context.get(schedulerContext, Clock.Clock);
    const state: { ready?: Context.Context<R>; current?: InitAttempt<R, E> | undefined } = {};
    const waitAttempt = (attempt: InitAttempt<R, E>): Promise<Context.Context<R>> => {
        if (attempt.exit !== undefined) {
            return Effect.runPromise(attempt.exit);
        }
        if (state.ready !== undefined) {
            return Promise.resolve(state.ready);
        }
        if (clock.monotonicTimeNanosUnsafe() - attempt.startedAt >= INIT_STALE_NS) {
            return Promise.reject(new Error('Isolate initialization timed out'));
        }
        return scheduler.wait(INIT_POLL_MS).then(() => waitAttempt(attempt));
    };
    const build = (sourceEnv: Cloudflare.Env): Promise<Context.Context<R>> => {
        if (state.ready !== undefined) {
            return Promise.resolve(state.ready);
        }
        const startedAt = clock.monotonicTimeNanosUnsafe();
        if (state.current !== undefined && startedAt - state.current.startedAt < INIT_STALE_NS) {
            const active = state.current;
            return waitAttempt(active).catch(() => {
                if (state.ready !== undefined) {
                    return state.ready;
                }
                if (active.exit !== undefined && Exit.isFailure(active.exit)) {
                    return Effect.runPromise(active.exit);
                }
                return build(sourceEnv);
            });
        }
        const attempt: InitAttempt<R, E> = { startedAt };
        state.current = attempt;
        const isolateBase = Layer.mergeAll(Layer.succeed(Scheduler.Scheduler, SYNC_SCHEDULER), Layer.succeed(Env, sourceEnv), ConfigProvider.layer(envConfigProvider(sourceEnv)));
        return Effect.runPromiseWith(schedulerContext)(
            Effect.gen(function* () {
                const scope = yield* Scope.make();
                attempt.scope = scope;
                const exit = yield* Effect.exit(Layer.buildWithScope(Layer.provideMerge(layer, isolateBase), scope));
                attempt.exit = exit;
                if (Exit.isFailure(exit)) {
                    if (state.current === attempt) {
                        state.current = undefined;
                    }
                    yield* Scope.close(scope, exit).pipe(Effect.ignore);
                    return yield* exit;
                }
                if (state.ready !== undefined) {
                    yield* Scope.close(scope, Exit.void).pipe(Effect.ignore);
                    return state.ready;
                }
                state.ready = exit.value;
                if (state.current === attempt) {
                    state.current = undefined;
                }
                return exit.value;
            }),
        );
    };
    return build;
};
const finalizeInvocation = <R>(invocation: Context.Context<R>, scope: Scope.Closeable, exit: Exit.Exit<unknown, unknown>, pending: Set<Promise<unknown>>, flushTimeout: Duration.Duration): Promise<void> => {
    const flusher = Context.getOrUndefined(invocation, OtlpExporter.Flusher);
    const cleanup = Scope.close(scope, exit).pipe(Effect.ignore({ log: 'Error' }), Effect.andThen(flusher === undefined ? Effect.void : flusher.flush.pipe(Effect.timeoutOption(flushTimeout), Effect.ignore({ log: 'Error' }))));
    return drainPending(pending)
        .then(() => Effect.runPromiseWith(invocation)(cleanup))
        .catch(Function.constVoid);
};
const runInvocation = <R, A, E>(
    getContext: (sourceEnv: Cloudflare.Env) => Promise<Context.Context<R>>,
    sourceEnv: Cloudflare.Env,
    execution: ExecutionContext,
    flushTimeout: Duration.Duration,
    effect: Effect.Effect<A, E, R | Execution | Env | Scope.Scope>,
    annotations?: Record.ReadonlyRecord<string, unknown>,
): Promise<A> =>
    getContext(sourceEnv).then((isolateContext) => {
        const pending = new Set<Promise<unknown>>();
        const invocation = isolateContext.pipe(Context.add(Execution, execution), Context.add(Env, sourceEnv), Context.add(Pending, pending), Context.add(ConfigProvider.ConfigProvider, envConfigProvider(sourceEnv)));
        return Effect.runPromiseWith(invocation)(
            Effect.gen(function* () {
                const scope = yield* Scope.make('parallel');
                const program = annotations === undefined ? effect : Effect.annotateLogs(effect, annotations);
                const exit = yield* program.pipe(Scope.provide(scope), Effect.exit);
                execution.waitUntil(finalizeInvocation(invocation, scope, exit, pending, flushTimeout));
                return yield* exit;
            }),
        );
    });
const buildWebFetcher = <E, RReq>(
    http: Effect.Effect<HttpServerResponse.HttpServerResponse, E, RReq | HttpServerRequest.HttpServerRequest | Scope.Scope>,
    routerContext: () => Context.Context<never>,
    middleware: HttpMiddleware.HttpMiddleware,
    fetchMiddleware?: <FE, FR>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, FE, FR>) => Effect.Effect<HttpServerResponse.HttpServerResponse, FE, FR>,
) => {
    const applied = fetchMiddleware === undefined ? http : fetchMiddleware(http);
    const handled = HttpEffect.toHandled(
        applied,
        (serverRequest, response) =>
            Effect.flatMap(Effect.context<never>(), (context) => {
                const withoutBody = serverRequest.method === 'HEAD';
                const transferred = HttpServerResponse.omitsBody(response, withoutBody) ? response : HttpEffect.scopeTransferToStream(response);
                const sourceSignal = Predicate.hasProperty(serverRequest.source, 'signal') && serverRequest.source.signal instanceof AbortSignal ? serverRequest.source.signal : undefined;
                responseResolvers.get(serverRequest)?.(HttpServerResponse.toWeb(transferred, { withoutBody, context, ...(sourceSignal === undefined ? {} : { signal: sourceSignal }) }));
                return Effect.void;
            }),
        middleware,
    );
    return (request: Request, invocation: Context.Context<never>): Promise<Response> => {
        const { promise, resolve } = Promise.withResolvers<Response>();
        const serverRequest = HttpServerRequest.fromWeb(request);
        responseResolvers.set(serverRequest, resolve);
        const merged = Context.merge(routerContext(), invocation).pipe(Context.add(HttpServerRequest.HttpServerRequest, serverRequest));
        const reqContext = Context.makeUnsafe<RReq | HttpServerRequest.HttpServerRequest>(merged.mapUnsafe);
        const fiber = Effect.runForkWith(reqContext)(handled);
        const { signal } = request;
        const onAbort = () => fiber.interruptUnsafe(undefined, HttpServerError.ClientAbort.annotation);
        if (fiber.pollUnsafe() === undefined) {
            if (signal.aborted) {
                onAbort();
            } else {
                signal.addEventListener('abort', onAbort, { once: true });
            }
            fiber.addObserver(() => {
                signal.removeEventListener('abort', onAbort);
                resolve(new Response(null, { status: 500 }));
            });
        } else {
            resolve(new Response(null, { status: 500 }));
        }
        return promise;
    };
};
const processQueueMessage = <R, EQ, S extends Schema.Decoder<unknown, R>>(
    queueName: string,
    decode: (input: unknown) => Effect.Effect<S['Type'], Schema.SchemaError, R>,
    work: NonNullable<Handlers<R, never, never, never, never, never, EQ, S, never, never>['queue']>['work'],
    onDecodeError: NonNullable<Handlers<R, never, never, never, never, never, EQ, S, never, never>['queue']>['onDecodeError'],
) =>
    Effect.fnUntraced(function* (message: Message) {
        let settled = false;
        const settle = (action: () => void) => {
            if (settled) {
                return;
            }
            settled = true;
            action();
        };
        const ack = () => settle(() => message.ack());
        const retry = (options?: QueueRetryOptions) => settle(() => message.retry(options));
        const exit = yield* Effect.gen(function* () {
            const decoded = yield* decode(message.body);
            yield* Effect.scoped(work(decoded, { id: message.id, attempts: message.attempts, timestamp: message.timestamp, queue: queueName, ack, retry }));
        }).pipe(
            Effect.withSpan(`process ${queueName}`, {
                kind: 'consumer',
                attributes: {
                    [ATTR_MESSAGING_OPERATION_TYPE]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS,
                    [ATTR_MESSAGING_DESTINATION_NAME]: queueName,
                    [ATTR_MESSAGING_MESSAGE_ID]: message.id,
                    'cloudflare.queue.attempts': message.attempts,
                },
            }),
            Effect.exit,
        );
        if (Exit.isSuccess(exit)) {
            ack();
            return;
        }
        const decodeError = Cause.findErrorOption(exit.cause).pipe(Option.filter(Schema.isSchemaError));
        if (Option.isSome(decodeError)) {
            yield* Effect.logError(decodeError.value);
            if (onDecodeError === undefined) {
                ack();
            } else {
                yield* onDecodeError(decodeError.value, message).pipe(Effect.ignore({ log: 'Error' }));
            }
            return;
        }
        yield* Effect.logError(exit.cause);
        retry();
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const createWorker = <R, E, AF = never, EF = never, HE = never, HGE = never, ES = never, EQ = never, S extends Schema.Decoder<unknown, R> = Schema.Decoder<unknown, never>, ET = never, EE = never>(
    provided: Layer.Layer<R, E, Env>,
    handlers: Handlers<R, AF, EF, HE, HGE, ES, EQ, S, ET, EE>,
): ExportedHandler<Cloudflare.Env> => {
    const flushTimeout = handlers.flushTimeout === undefined ? Duration.seconds(5) : Duration.fromInputUnsafe(handlers.flushTimeout);
    const baseMiddleware = handlers.disableLogger === true ? HttpMiddleware.baggage : Function.flow(HttpMiddleware.logger, HttpMiddleware.baggage);
    const captured: { routerContext: Context.Context<never> } = { routerContext: Context.empty() };
    const captureContext = HttpRouter.use(() =>
        Effect.flatMap(Effect.context<never>(), (ctx) =>
            Effect.sync(() => {
                captured.routerContext = ctx;
            }),
        ),
    );
    class LocalFetch extends Context.Service<LocalFetch, (request: Request, invocation: Context.Context<R | Execution | Env>) => Promise<Response>>()('@rasm/web-hosting/cloudflare/worker/LocalFetch') {}
    const fetchHandler =
        handlers.fetch === undefined
            ? undefined
            : Layer.effect(
                  LocalFetch,
                  Effect.map(HttpRouter.toHttpEffect(Layer.provideMerge(captureContext, handlers.fetch).pipe(Layer.provide(HttpServer.layerServices))), (http) => buildWebFetcher(http, () => captured.routerContext, baseMiddleware, handlers.fetchMiddleware)),
              );
    const getFetchContext = fetchHandler === undefined ? undefined : createIsolateInitializer(Layer.provideMerge(fetchHandler, provided));
    const getContext: (sourceEnv: Cloudflare.Env) => Promise<Context.Context<R>> = getFetchContext ?? createIsolateInitializer(provided);
    const exported: ExportedHandler<Cloudflare.Env> = {};
    if (getFetchContext !== undefined) {
        exported.fetch = (request, currentEnv, execution) => {
            if (handlers.passThroughOnException === true) {
                execution.passThroughOnException();
            }
            const cfRay = request.headers.get('cf-ray');
            return runInvocation(
                getFetchContext,
                currentEnv,
                execution,
                flushTimeout,
                Effect.gen(function* () {
                    const handle = yield* LocalFetch;
                    const invocation = yield* Effect.context<R | Execution | Env>();
                    return yield* Effect.promise(() => handle(request, invocation));
                }),
                cfRay === null ? undefined : { cfRay },
            );
        };
    }
    if (handlers.scheduled !== undefined) {
        const { scheduled } = handlers;
        exported.scheduled = (controller, currentEnv, execution) =>
            runInvocation(
                getContext,
                currentEnv,
                execution,
                flushTimeout,
                Effect.suspend(() => scheduled(controller)).pipe(
                    Effect.withSpan(`scheduled ${controller.cron}`, {
                        attributes: {
                            [ATTR_FAAS_TRIGGER]: FAAS_TRIGGER_VALUE_TIMER,
                            [ATTR_FAAS_CRON]: controller.cron,
                            [ATTR_FAAS_INVOCATION_START_TIME]: DateTime.formatIso(DateTime.makeUnsafe(controller.scheduledTime)),
                        },
                    }),
                    Effect.asVoid,
                ),
            );
    }
    if (handlers.queue !== undefined) {
        const { schema, work, concurrency = 4, onDecodeError } = handlers.queue;
        const decode = Schema.decodeUnknownEffect(schema);
        exported.queue = (batch, currentEnv, execution) => runInvocation(getContext, currentEnv, execution, flushTimeout, Effect.forEach(batch.messages, processQueueMessage(batch.queue, decode, work, onDecodeError), { concurrency, discard: true }));
    }
    if (handlers.tail !== undefined) {
        const { tail } = handlers;
        exported.tail = (events, currentEnv, execution) => runInvocation(getContext, currentEnv, execution, flushTimeout, Effect.suspend(() => tail(events)).pipe(Effect.withSpan('tail'), Effect.asVoid));
    }
    if (handlers.email !== undefined) {
        const { email } = handlers;
        exported.email = (message, currentEnv, execution) => runInvocation(getContext, currentEnv, execution, flushTimeout, Effect.suspend(() => email(message)).pipe(Effect.withSpan('email'), Effect.asVoid));
    }
    return exported;
};

const Worker = Object.assign(createWorker, {
    Execution,
    Env,
    waitUntil,
    telemetry,
    kv: kvLayer,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Worker };
