import { layer as cloudflareTracer } from '@effect/platform-cloudflare/CloudflareTracer';
import { ATTR_FAAS_CRON, ATTR_FAAS_INVOCATION_START_TIME, ATTR_FAAS_TRIGGER, ATTR_MESSAGING_DESTINATION_NAME, ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_TYPE, FAAS_TRIGGER_VALUE_TIMER, MESSAGING_OPERATION_TYPE_VALUE_PROCESS } from '@opentelemetry/semantic-conventions/incubating';
import type { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Cause, Clock, ConfigProvider, Context, DateTime, Duration, Effect, Exit, Function, Layer, Option, Predicate, type Record, References, Scheduler, Schema, Scope, Stream } from 'effect';
import { FetchHttpClient, HttpEffect, HttpMiddleware, HttpRouter, HttpServer, HttpServerError, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { KeyValueStore } from 'effect/persistence';

// --- [TYPES] ---------------------------------------------------------------------------

interface Handlers<R, AF, EF, HE, HGE, ES, EQ, S extends Schema.Decoder<unknown, R>, ET, EE> {
    readonly fetch?: Layer.Layer<AF, EF, R | Env | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Requires', R | Execution | Env> | HttpRouter.Request<'GlobalRequires', R | Execution | Env> | HttpRouter.Request<'Error', HE> | HttpRouter.Request<'GlobalError', HGE>>;
    readonly fetchMiddleware?: <E, RReq>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, RReq>) => Effect.Effect<HttpServerResponse.HttpServerResponse, E, RReq | HttpServerRequest.HttpServerRequest>;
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
interface IsolateState<R> {
    readonly context: Context.Context<R>;
    readonly usesIsolateConfig: boolean;
}
interface InitAttempt<R, E> {
    readonly startedAt: bigint;
    exit?: Exit.Exit<IsolateState<R>, E>;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Execution extends Context.Service<Execution, ExecutionContext>()('@rasm/web-hosting/cloudflare/worker/Execution') {}

class Env extends Context.Service<Env, Cloudflare.Env>()('@rasm/web-hosting/cloudflare/worker/Env') {}

class Pending extends Context.Service<Pending, Set<Promise<unknown>>>()('@rasm/web-hosting/cloudflare/worker/Pending') {}

class FetchHandler extends Context.Service<FetchHandler, (request: Request, invocation: Context.Context<Execution | Env | Pending>) => Promise<Response>>()('@rasm/web-hosting/cloudflare/worker/FetchHandler') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONFIG]

const configProviders = new WeakMap<object, ConfigProvider.ConfigProvider>();
const isSecretsStore = (value: unknown): value is { readonly get: () => Promise<string> } =>
    Predicate.isObject(value) &&
    Predicate.hasProperty(value, 'get') &&
    Predicate.isFunction(value.get) &&
    value.get.length === 0 &&
    !('put' in value) &&
    !('head' in value) &&
    !('delete' in value) &&
    !('list' in value) &&
    !('idFromName' in value) &&
    !('create' in value) &&
    !('fetch' in value) &&
    !('connect' in value) &&
    !('send' in value) &&
    !('prepare' in value);
const isPlainJsonValue = (value: unknown): boolean => Predicate.isNumber(value) || Predicate.isBoolean(value) || value === null || globalThis.Array.isArray(value) || (Predicate.isObject(value) && (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null));
const envConfigProvider = (env: Cloudflare.Env): ConfigProvider.ConfigProvider =>
    configProviders.getOrInsertComputed(env, () => {
        const stringEnv: Record<string, string> = {};
        const jsonEnv: Record<string, unknown> = {};
        const secretBindings = new Map<string, { readonly get: () => Promise<string> }>();
        for (const [key, value] of Object.entries(env)) {
            if (Predicate.isString(value)) {
                stringEnv[key] = value;
            } else if (isSecretsStore(value)) {
                secretBindings.set(key, value);
            } else if (isPlainJsonValue(value)) {
                jsonEnv[key] = value;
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
            }).pipe(Effect.map(ConfigProvider.makeValue));
        });
        return ConfigProvider.orElse(base, secretsProvider);
    });

// --- [LIFECYCLE]

const SYNC_SCHEDULER = new Scheduler.MixedScheduler('sync');
const INIT_STALE_NS = Duration.toNanosUnsafe(Duration.seconds(15));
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
const createIsolateInitializer = <R, E>(layer: Layer.Layer<R, E, Env>) => {
    const schedulerContext = Context.make(Scheduler.Scheduler, SYNC_SCHEDULER);
    const clock = Context.get(schedulerContext, Clock.Clock);
    const state: { ready?: IsolateState<R>; current?: InitAttempt<R, E> | undefined } = {};
    const waitAttempt = (attempt: InitAttempt<R, E>): Promise<IsolateState<R>> => {
        if (attempt.exit !== undefined) {
            return Effect.runPromise(attempt.exit);
        }
        if (state.ready !== undefined) {
            return Promise.resolve(state.ready);
        }
        if (clock.monotonicTimeNanosUnsafe() - attempt.startedAt >= INIT_STALE_NS) {
            return Promise.reject(new Cause.TimeoutError('Isolate initialization'));
        }
        return scheduler.wait(Duration.toMillis(Duration.millis(20))).then(() => waitAttempt(attempt));
    };
    const build = (env: Cloudflare.Env): Promise<IsolateState<R>> => {
        if (state.ready !== undefined) {
            return Promise.resolve(state.ready);
        }
        const startedAt = clock.monotonicTimeNanosUnsafe();
        if (state.current !== undefined && startedAt - state.current.startedAt < INIT_STALE_NS) {
            return waitAttempt(state.current).catch((error: unknown) => {
                if (state.ready !== undefined) {
                    return state.ready;
                }
                if (Cause.isTimeoutError(error)) {
                    return build(env);
                }
                throw error;
            });
        }
        const attempt: InitAttempt<R, E> = { startedAt };
        state.current = attempt;
        const baseConfig = envConfigProvider(env);
        const isolateBase = Layer.mergeAll(Layer.succeed(Scheduler.Scheduler, SYNC_SCHEDULER), Layer.succeed(Env, env), ConfigProvider.layer(baseConfig));
        return Effect.runPromiseWith(schedulerContext)(
            Effect.gen(function* () {
                const scope = yield* Scope.make();
                const built = yield* layer.pipe(Layer.provideMerge(isolateBase), Layer.buildWithScope(scope), Effect.exit);
                const exit = Exit.map(built, (context) => ({ context, usesIsolateConfig: Context.get(context, ConfigProvider.ConfigProvider) === baseConfig }));
                attempt.exit = exit;
                if (state.current === attempt) {
                    state.current = undefined;
                }
                if (Exit.isFailure(exit)) {
                    yield* Scope.close(scope, exit).pipe(Effect.ignore);
                    return yield* exit;
                }
                if (state.ready !== undefined) {
                    yield* Scope.close(scope, Exit.void).pipe(Effect.ignore);
                    return state.ready;
                }
                state.ready = exit.value;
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
const runInvocation = <R, A, E>(getState: (env: Cloudflare.Env) => Promise<IsolateState<R>>, env: Cloudflare.Env, execution: ExecutionContext, flushTimeout: Duration.Duration, effect: Effect.Effect<A, E, R | Execution | Env | Pending | Scope.Scope>, annotations?: Record.ReadonlyRecord<string, unknown>): Promise<A> =>
    getState(env).then(({ context: isolateContext, usesIsolateConfig }) => {
        const pending = new Set<Promise<unknown>>();
        const baseInvocation = isolateContext.pipe(Context.add(Execution, execution), Context.add(Env, env), Context.add(Pending, pending));
        const invocation = usesIsolateConfig ? Context.add(baseInvocation, ConfigProvider.ConfigProvider, envConfigProvider(env)) : baseInvocation;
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

// --- [FETCH]

const internalErrorResponse = () => new Response(null, { status: HttpStatus.fromLiteral('InternalServerError') });
const buildWebFetcher = <E, RReq>(
    http: Effect.Effect<HttpServerResponse.HttpServerResponse, E, RReq | HttpServerRequest.HttpServerRequest | Scope.Scope>,
    routerContext: Context.Context<never>,
    usesIsolateConfig: boolean,
    middleware: HttpMiddleware.HttpMiddleware,
    fetchMiddleware?: <FE, FR>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, FE, FR>) => Effect.Effect<HttpServerResponse.HttpServerResponse, FE, FR | HttpServerRequest.HttpServerRequest>,
) => {
    const resolvers = new WeakMap<HttpServerRequest.HttpServerRequest, (response: () => Response) => void>();
    const applied = fetchMiddleware === undefined ? http : fetchMiddleware(http);
    const handled = HttpEffect.toHandled(
        applied,
        (serverRequest, response) =>
            Effect.gen(function* () {
                const context = yield* Effect.context<never>();
                const scope = Context.getOrUndefined(context, Scope.Scope);
                if (scope !== undefined) {
                    const { promise: scopeDone, resolve: resolveScope } = Promise.withResolvers<void>();
                    Context.getOrUndefined(context, Pending)?.add(scopeDone);
                    yield* Scope.addFinalizer(scope, Effect.sync(resolveScope));
                }
                const withoutBody = serverRequest.method === 'HEAD';
                const transferred = HttpServerResponse.omitsBody(response, withoutBody) ? response : HttpEffect.scopeTransferToStream(response);
                const sourceSignal = Predicate.hasProperty(serverRequest.source, 'signal') && serverRequest.source.signal instanceof AbortSignal ? serverRequest.source.signal : undefined;
                resolvers.get(serverRequest)?.(() => HttpServerResponse.toWeb(transferred, { withoutBody, context, ...(sourceSignal === undefined ? {} : { signal: sourceSignal }) }));
            }),
        middleware,
    );
    return (request: Request, invocation: Context.Context<Execution | Env | Pending>): Promise<Response> => {
        const { promise, resolve } = Promise.withResolvers<Response>();
        const { promise: fiberDone, resolve: resolveFiber } = Promise.withResolvers<void>();
        const execution = Context.get(invocation, Execution);
        const env = Context.get(invocation, Env);
        const pending = Context.get(invocation, Pending);
        pending.add(fiberDone);
        let resolved = false;
        const settleResponse = (buildResponse: () => Response) => {
            if (!resolved) {
                resolved = true;
                resolve(buildResponse());
            }
        };
        const serverRequest = HttpServerRequest.fromWeb(request);
        resolvers.set(serverRequest, settleResponse);
        const baseContext = routerContext.pipe(Context.add(Execution, execution), Context.add(Env, env), Context.add(Pending, pending), Context.add(References.CurrentLogAnnotations, Context.get(invocation, References.CurrentLogAnnotations)), Context.add(HttpServerRequest.HttpServerRequest, serverRequest));
        const requestContext = usesIsolateConfig ? Context.add(baseContext, ConfigProvider.ConfigProvider, envConfigProvider(env)) : baseContext;
        const fiber = Effect.runForkWith(Context.makeUnsafe<RReq | HttpServerRequest.HttpServerRequest>(requestContext.mapUnsafe))(handled);
        const signal = request.signal instanceof AbortSignal ? request.signal : undefined;
        const onAbort = () => fiber.interruptUnsafe(undefined, HttpServerError.ClientAbort.annotation);
        if (fiber.pollUnsafe() === undefined) {
            if (signal?.aborted === true) {
                onAbort();
            } else {
                signal?.addEventListener('abort', onAbort, { once: true });
            }
            fiber.addObserver(() => {
                signal?.removeEventListener('abort', onAbort);
                resolveFiber();
                settleResponse(internalErrorResponse);
            });
        } else {
            resolveFiber();
            settleResponse(internalErrorResponse);
        }
        return promise;
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const kvError = (method: string, key?: string) => (cause: unknown) =>
    new KeyValueStore.KeyValueStoreError({
        method,
        message: `KV ${method}${key === undefined ? '' : `(${key})`} failed`,
        ...(key === undefined ? {} : { key }),
        cause,
    });
const kv = (namespace: KVNamespace) => {
    const listKeys = (method: string, options?: { readonly prefix?: string; readonly limit?: number }) =>
        Stream.paginate<string | undefined, string, KeyValueStore.KeyValueStoreError>(undefined, (cursor) =>
            Effect.tryPromise({
                try: () => namespace.list({ ...options, ...(cursor === undefined ? {} : { cursor }) }),
                catch: kvError(method),
            }).pipe(
                Effect.map((page) => {
                    const next = !page.list_complete && page.cursor !== '' && page.cursor !== cursor ? Option.some(page.cursor) : Option.none();
                    return [page.keys.map(({ name }) => name), next] as const;
                }),
            ),
        );
    const deleteKeys = (method: string, options?: { readonly prefix?: string }) =>
        listKeys(method, options).pipe(
            Stream.mapEffect((key) => Effect.tryPromise({ try: () => namespace.delete(key), catch: kvError(method, key) }), { concurrency: 10 }),
            Stream.runDrain,
        );
    return Layer.succeed(
        KeyValueStore.KeyValueStore,
        KeyValueStore.make({
            get: (key) => Effect.tryPromise({ try: () => namespace.get(key, 'text'), catch: kvError('get', key) }).pipe(Effect.map((value) => value ?? undefined)),
            getUint8Array: (key) => Effect.tryPromise({ try: () => namespace.get(key, 'arrayBuffer'), catch: kvError('getUint8Array', key) }).pipe(Effect.map((value) => (value === null ? undefined : new Uint8Array(value)))),
            set: (key, value) => Effect.tryPromise({ try: () => namespace.put(key, value), catch: kvError('set', key) }),
            remove: (key) => Effect.tryPromise({ try: () => namespace.delete(key), catch: kvError('remove', key) }),
            keys: Stream.runCollect(listKeys('keys')),
            isEmpty: Stream.runHead(listKeys('isEmpty', { limit: 1 })).pipe(Effect.map(Option.isNone)),
            size: Stream.runCount(listKeys('size')),
            clear: deleteKeys('clear'),
            clearPrefix: (prefix) => deleteKeys('clearPrefix', { prefix }),
        }),
    );
};
const telemetry = (options?: Omit<Parameters<typeof OtlpTelemetry.layerFromConfig>[0], 'runtimeMetrics'>) =>
    Layer.unwrap(Effect.promise(() => import('@rasm/telemetry/otlp')).pipe(Effect.map(({ OtlpTelemetry: Otlp }) => Otlp.layerFromConfig({ ...options, runtimeMetrics: false })))).pipe(Layer.provideMerge(Layer.merge(cloudflareTracer, FetchHttpClient.layer)));
const createWorker = <R, E, AF = never, EF = never, HE = never, HGE = never, ES = never, EQ = never, S extends Schema.Decoder<unknown, R> = Schema.Decoder<unknown, never>, ET = never, EE = never>(
    layer: Layer.Layer<R, E, Env>,
    handlers: Handlers<R, AF, EF, HE, HGE, ES, EQ, S, ET, EE>,
): ExportedHandler<Cloudflare.Env> => {
    const flushTimeout = handlers.flushTimeout === undefined ? Duration.seconds(5) : Duration.fromInputUnsafe(handlers.flushTimeout);
    const { fetch: fetchRoutes } = handlers;
    const fetchLayer =
        fetchRoutes === undefined
            ? undefined
            : Layer.effect(
                  FetchHandler,
                  Effect.gen(function* () {
                      const baseMiddleware = handlers.disableLogger === true ? HttpMiddleware.baggage : Function.flow(HttpMiddleware.logger, HttpMiddleware.baggage);
                      const isolateConfigProvider = yield* ConfigProvider.ConfigProvider;
                      const captured: { routerContext: Context.Context<never> } = { routerContext: Context.empty() };
                      const captureContext = HttpRouter.use(() =>
                          Effect.gen(function* () {
                              captured.routerContext = yield* Effect.context<never>();
                          }),
                      );
                      const http = yield* captureContext.pipe(Layer.provideMerge(fetchRoutes), Layer.provide(HttpServer.layerServices), HttpRouter.toHttpEffect);
                      const usesIsolateConfig = Context.get(captured.routerContext, ConfigProvider.ConfigProvider) === isolateConfigProvider;
                      return buildWebFetcher(http, captured.routerContext, usesIsolateConfig, baseMiddleware, handlers.fetchMiddleware);
                  }),
              );
    const getFetchState = fetchLayer === undefined ? undefined : createIsolateInitializer(Layer.provideMerge(fetchLayer, layer));
    const getState: (env: Cloudflare.Env) => Promise<IsolateState<R>> = getFetchState ?? createIsolateInitializer(layer);
    const exported: ExportedHandler<Cloudflare.Env> = {};
    if (getFetchState !== undefined) {
        exported.fetch = (request, env, execution) => {
            if (handlers.passThroughOnException === true) {
                execution.passThroughOnException();
            }
            const cfRay = request.headers.get('cf-ray');
            return runInvocation(
                getFetchState,
                env,
                execution,
                flushTimeout,
                Effect.gen(function* () {
                    const handle = yield* FetchHandler;
                    const invocation = yield* Effect.context<Execution | Env | Pending>();
                    return yield* Effect.promise(() => handle(request, invocation));
                }),
                cfRay === null ? undefined : { cfRay },
            );
        };
    }
    if (handlers.scheduled !== undefined) {
        const { scheduled } = handlers;
        exported.scheduled = (controller, env, execution) =>
            runInvocation(
                getState,
                env,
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
        exported.queue = (batch, env, execution) =>
            runInvocation(
                getState,
                env,
                execution,
                flushTimeout,
                Effect.forEach(
                    batch.messages,
                    (message) =>
                        Effect.gen(function* () {
                            let settled = false;
                            const ack = () => {
                                if (!settled) {
                                    settled = true;
                                    message.ack();
                                }
                            };
                            const retry = (options?: QueueRetryOptions) => {
                                if (!settled) {
                                    settled = true;
                                    message.retry(options);
                                }
                            };
                            const decoded = yield* Effect.exit(decode(message.body));
                            if (Exit.isFailure(decoded)) {
                                const decodeError = decoded.cause.pipe(Cause.findErrorOption, Option.filter(Schema.isSchemaError), Option.getOrUndefined);
                                if (decodeError === undefined) {
                                    yield* Effect.logError(decoded.cause);
                                    retry();
                                    return;
                                }
                                yield* Effect.logError(decodeError);
                                if (onDecodeError === undefined) {
                                    ack();
                                    return;
                                }
                                const handled = yield* onDecodeError(decodeError, message).pipe(Effect.scoped, Effect.exit);
                                if (Exit.isFailure(handled)) {
                                    yield* Effect.logError(handled.cause);
                                    retry();
                                }
                                return;
                            }
                            const outcome = yield* work(decoded.value, { id: message.id, attempts: message.attempts, timestamp: message.timestamp, queue: batch.queue, ack, retry }).pipe(Effect.scoped, Effect.exit);
                            if (Exit.isSuccess(outcome)) {
                                ack();
                                return;
                            }
                            yield* Effect.logError(outcome.cause);
                            retry();
                        }).pipe(
                            Effect.withSpan(`process ${batch.queue}`, {
                                kind: 'consumer',
                                attributes: {
                                    [ATTR_MESSAGING_OPERATION_TYPE]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS,
                                    [ATTR_MESSAGING_DESTINATION_NAME]: batch.queue,
                                    [ATTR_MESSAGING_MESSAGE_ID]: message.id,
                                    'cloudflare.queue.attempts': message.attempts,
                                },
                            }),
                        ),
                    { concurrency, discard: true },
                ),
            );
    }
    if (handlers.tail !== undefined) {
        const { tail } = handlers;
        exported.tail = (events, env, execution) => runInvocation(getState, env, execution, flushTimeout, Effect.suspend(() => tail(events)).pipe(Effect.withSpan('tail'), Effect.asVoid));
    }
    if (handlers.email !== undefined) {
        const { email } = handlers;
        exported.email = (message, env, execution) => runInvocation(getState, env, execution, flushTimeout, Effect.suspend(() => email(message)).pipe(Effect.withSpan('email'), Effect.asVoid));
    }
    return exported;
};

const Worker = Object.assign(createWorker, {
    Execution,
    Env,
    waitUntil,
    telemetry,
    kv,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Worker };
