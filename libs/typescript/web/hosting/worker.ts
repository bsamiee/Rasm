import { layer as cloudflareTracer } from '@effect/platform-cloudflare/CloudflareTracer';
import { ATTR_FAAS_CRON, ATTR_FAAS_INVOCATION_START_TIME, ATTR_FAAS_TRIGGER, ATTR_MESSAGING_DESTINATION_NAME, ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_TYPE, FAAS_TRIGGER_VALUE_TIMER, MESSAGING_OPERATION_TYPE_VALUE_PROCESS } from '@opentelemetry/semantic-conventions/incubating';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { ConfigProvider, Context, DateTime, Duration, Effect, Exit, Function, Layer, Predicate, Record, Scheduler, Schema, Scope } from 'effect';
import { FetchHttpClient, HttpEffect, HttpMiddleware, HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';

// --- [TYPES] ---------------------------------------------------------------------------

interface QueueOptions<S extends Schema.Top, E, R> {
    readonly schema: S;
    readonly work: (body: S['Type'], delivery: Pick<Message, 'id' | 'attempts' | 'timestamp'> & { readonly queue: string; readonly retry: (options?: QueueRetryOptions) => void; readonly ack: () => void }) => Effect.Effect<unknown, E, R | Execution | Scope.Scope>;
    readonly concurrency?: number;
    readonly onDecodeError?: (error: Schema.SchemaError, message: Message) => Effect.Effect<void, never, Execution>;
}
interface Handlers<R, AF, EF, HE, HGE, ES, EQ, S extends Schema.Decoder<unknown, R>, ET, EE> {
    readonly fetch?: Layer.Layer<AF, EF, Env | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Requires', Execution | Env> | HttpRouter.Request<'GlobalRequires', Execution | Env> | HttpRouter.Request<'Error', HE> | HttpRouter.Request<'GlobalError', HGE>>;
    readonly fetchMiddleware?: HttpMiddleware.HttpMiddleware;
    readonly disableLogger?: boolean;
    readonly passThroughOnException?: boolean;
    readonly scheduled?: (controller: ScheduledController) => Effect.Effect<unknown, ES, R | Execution | Scope.Scope>;
    readonly queue?: QueueOptions<S, EQ, R>;
    readonly tail?: (events: readonly TraceItem[]) => Effect.Effect<unknown, ET, R | Execution | Scope.Scope>;
    readonly email?: (message: ForwardableEmailMessage) => Effect.Effect<unknown, EE, R | Execution | Scope.Scope>;
    readonly flushTimeout?: Duration.Input;
}
interface IsolateSlot<R> {
    state: 'idle' | 'initializing' | 'ready';
    startedAt: number;
    context?: Context.Context<R>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const syncScheduler = new Scheduler.MixedScheduler('sync');
const schedulerContext = Context.make(Scheduler.Scheduler, syncScheduler);
const INIT_POLL_MS = 20;
const INIT_STALE_MS = 15_000;
const DEFAULT_FLUSH_TIMEOUT = Duration.seconds(5);
const DEFAULT_QUEUE_CONCURRENCY = 4;

// --- [SERVICES] ------------------------------------------------------------------------

class Execution extends Context.Service<Execution, ExecutionContext>()('@rasm/web-hosting/worker/Execution') {}

class Env extends Context.Service<Env, Cloudflare.Env>()('@rasm/web-hosting/worker/Env') {}

class Pending extends Context.Service<Pending, Set<Promise<unknown>>>()('@rasm/web-hosting/worker/Pending') {}

class ResponseBox extends Context.Service<ResponseBox, { response?: Response }>()('@rasm/web-hosting/worker/ResponseBox') {}

class FetchHandler extends Context.Service<FetchHandler, (request: Request, invocation: Context.Context<Execution | Env>) => Promise<Response>>()('@rasm/web-hosting/worker/FetchHandler') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSecretsStore = (value: unknown): value is { readonly get: () => Promise<string> } => Predicate.isObject(value) && Predicate.hasProperty(value, 'get') && Predicate.isFunction(value.get);
const isPlainJsonValue = (value: unknown): boolean => !Predicate.isObject(value) || Array.isArray(value) || Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null;
const envConfigProvider = (source: Cloudflare.Env): ConfigProvider.ConfigProvider => {
    const entries = Record.toEntries({ ...source });
    const stringEnv: Record<string, string> = {};
    const jsonEnv: Record<string, unknown> = {};
    const secretBindings = new Map<string, { readonly get: () => Promise<string> }>();
    for (const [key, value] of entries) {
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
        if (path.length !== 1) {
            return Effect.undefined;
        }
        const [segment] = path;
        const binding = Predicate.isString(segment) ? secretBindings.get(segment) : undefined;
        if (binding === undefined) {
            return Effect.undefined;
        }
        return Effect.tryPromise({
            try: () => binding.get(),
            catch: (cause) => new ConfigProvider.SourceError({ message: `Failed to read Secrets Store binding ${segment}`, cause }),
        }).pipe(Effect.map((value) => ConfigProvider.makeValue(value)));
    });
    return ConfigProvider.orElse(base, secretsProvider);
};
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
    const task = effect.pipe(Effect.tapCause(Effect.logError), Effect.scoped, Effect.runPromiseWith(services)).catch(Function.constVoid);
    pending?.add(task);
    execution.waitUntil(task);
});
const passThroughOnException = Effect.flatMap(Execution, (execution) => Effect.sync(() => execution.passThroughOnException()));
const telemetry = (options?: Omit<Parameters<typeof OtlpTelemetry.layerFromConfig>[0], 'runtimeMetrics'>) => OtlpTelemetry.layerFromConfig({ ...options, runtimeMetrics: false }).pipe(Layer.provideMerge(Layer.merge(cloudflareTracer, FetchHttpClient.layer)));
const createIsolateInitializer = <R, E>(layer: Layer.Layer<R, E, Env>) => {
    const slot: IsolateSlot<R> = { state: 'idle', startedAt: 0 };
    const waitWhileInitializing = (): Promise<void> => (slot.state === 'initializing' && performance.now() - slot.startedAt < INIT_STALE_MS ? scheduler.wait(INIT_POLL_MS).then(waitWhileInitializing) : Promise.resolve());
    const build = (sourceEnv: Cloudflare.Env): Promise<Context.Context<R>> => {
        if (slot.state === 'ready' && slot.context !== undefined) {
            return Promise.resolve(slot.context);
        }
        if (slot.state === 'initializing' && performance.now() - slot.startedAt < INIT_STALE_MS) {
            return waitWhileInitializing().then(() => (slot.state === 'ready' && slot.context !== undefined ? slot.context : build(sourceEnv)));
        }
        slot.state = 'initializing';
        slot.startedAt = performance.now();
        const isolateBase = Layer.mergeAll(Layer.succeed(Scheduler.Scheduler, syncScheduler), Layer.succeed(Env, sourceEnv), ConfigProvider.layer(envConfigProvider(sourceEnv)));
        return Effect.runPromiseWith(schedulerContext)(
            Effect.gen(function* () {
                const scope = yield* Scope.make();
                const exit = yield* Effect.exit(Layer.buildWithScope(Layer.provideMerge(layer, isolateBase), scope));
                if (Exit.isFailure(exit)) {
                    yield* Scope.close(scope, exit);
                }
                return yield* exit;
            }),
        )
            .then((built) => {
                slot.context = built;
                slot.state = 'ready';
                return built;
            })
            .catch((error: unknown) => {
                slot.state = 'idle';
                throw error;
            });
    };
    return build;
};
const finalizeInvocation = <R>(invocation: Context.Context<R>, scope: Scope.Closeable, exit: Exit.Exit<unknown, unknown>, pending: Set<Promise<unknown>>, flushTimeout: Duration.Duration): Promise<void> => {
    const flusher = Context.getOrUndefined(invocation, OtlpExporter.Flusher);
    const cleanup = Effect.gen(function* () {
        yield* Scope.close(scope, exit);
        if (flusher !== undefined) {
            yield* flusher.flush.pipe(Effect.timeoutOption(flushTimeout));
        }
    }).pipe(Effect.tapCause(Effect.logError));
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
        return Effect.runPromiseWith(schedulerContext)(
            Effect.gen(function* () {
                const scope = yield* Scope.make('parallel');
                const program = annotations === undefined ? effect : Effect.annotateLogs(effect, annotations);
                const exit = yield* program.pipe(Scope.provide(scope), Effect.provideContext(invocation), Effect.exit);
                execution.waitUntil(finalizeInvocation(invocation, scope, exit, pending, flushTimeout));
                return yield* exit;
            }),
        );
    });
const buildWebFetcher = <E>(http: Effect.Effect<HttpServerResponse.HttpServerResponse, E, Execution | Env | HttpServerRequest.HttpServerRequest | Scope.Scope>, middleware?: HttpMiddleware.HttpMiddleware) => {
    const handled = HttpEffect.toHandled(
        http,
        (serverRequest, response) =>
            Effect.flatMap(Effect.context<ResponseBox>(), (context) => {
                const box = Context.get(context, ResponseBox);
                const webResponse = HttpServerResponse.toWeb(response, { withoutBody: serverRequest.method === 'HEAD', context });
                const pending = Context.getOrUndefined(context, Pending);
                if (pending !== undefined && response.body._tag === 'Stream' && webResponse.body !== null && webResponse.status !== 101) {
                    const { readable, writable } = new TransformStream<Uint8Array, Uint8Array>();
                    pending.add(webResponse.body.pipeTo(writable).catch(Function.constVoid));
                    box.response = new Response(readable, webResponse);
                } else {
                    box.response = webResponse;
                }
                return Effect.void;
            }),
        middleware,
    );
    return (request: Request, invocation: Context.Context<Execution | Env>): Promise<Response> => {
        const box: { response?: Response } = {};
        const reqContext = invocation.pipe(Context.add(HttpServerRequest.HttpServerRequest, HttpServerRequest.fromWeb(request)), Context.add(ResponseBox, box));
        return Effect.runPromiseWith(reqContext)(handled).then(() => box.response ?? new Response(null, { status: 500 }));
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const createWorker = <R, E, AF = never, EF = never, HE = never, HGE = never, ES = never, EQ = never, S extends Schema.Decoder<unknown, R> = Schema.Decoder<unknown, never>, ET = never, EE = never>(
    provided: Layer.Layer<R, E>,
    handlers: Handlers<R, AF, EF, HE, HGE, ES, EQ, S, ET, EE>,
): ExportedHandler<Cloudflare.Env> => {
    const flushTimeout = handlers.flushTimeout === undefined ? DEFAULT_FLUSH_TIMEOUT : Duration.fromInputUnsafe(handlers.flushTimeout);
    const baseMiddleware = handlers.disableLogger === true ? HttpMiddleware.baggage : Function.flow(HttpMiddleware.baggage, HttpMiddleware.logger);
    const middleware = handlers.fetchMiddleware === undefined ? baseMiddleware : Function.flow(baseMiddleware, handlers.fetchMiddleware);
    const fetchLayer =
        handlers.fetch === undefined
            ? Layer.succeed(FetchHandler, () => Promise.resolve(new Response(null, { status: 404 })))
            : Layer.effect(
                  FetchHandler,
                  Effect.map(HttpRouter.toHttpEffect(handlers.fetch.pipe(Layer.provide(HttpServer.layerServices))), (http) => buildWebFetcher(http, middleware)),
              );
    const getContext = createIsolateInitializer(Layer.merge(provided, fetchLayer));
    const exported: ExportedHandler<Cloudflare.Env> = {};
    if (handlers.fetch !== undefined) {
        exported.fetch = (request, currentEnv, execution) => {
            if (handlers.passThroughOnException === true) {
                execution.passThroughOnException();
            }
            const cfRay = request.headers.get('cf-ray');
            return runInvocation(
                getContext,
                currentEnv,
                execution,
                flushTimeout,
                Effect.gen(function* () {
                    const handle = yield* FetchHandler;
                    const invocation = yield* Effect.context<Execution | Env>();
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
        const { schema, work, concurrency = DEFAULT_QUEUE_CONCURRENCY, onDecodeError } = handlers.queue;
        exported.queue = (batch, currentEnv, execution) =>
            runInvocation(
                getContext,
                currentEnv,
                execution,
                flushTimeout,
                Effect.forEach(
                    batch.messages,
                    (message) => {
                        let settled = false;
                        const ack = () => {
                            settled = true;
                            message.ack();
                        };
                        const retry = (options?: QueueRetryOptions) => {
                            settled = true;
                            message.retry(options);
                        };
                        return Schema.decodeUnknownEffect(schema)(message.body).pipe(
                            Effect.matchEffect({
                                onFailure: (decodeError) => Effect.logError(decodeError).pipe(Effect.andThen(onDecodeError === undefined ? Effect.sync(ack) : onDecodeError(decodeError, message))),
                                onSuccess: (decoded) =>
                                    Effect.scoped(work(decoded, { id: message.id, attempts: message.attempts, timestamp: message.timestamp, queue: batch.queue, ack, retry })).pipe(
                                        Effect.tapCause(Effect.logError),
                                        Effect.matchCause({
                                            onFailure: () => {
                                                if (!settled) {
                                                    retry();
                                                }
                                            },
                                            onSuccess: () => {
                                                if (!settled) {
                                                    ack();
                                                }
                                            },
                                        }),
                                    ),
                            }),
                            Effect.withSpan(`process ${batch.queue}`, {
                                kind: 'consumer',
                                attributes: {
                                    [ATTR_MESSAGING_OPERATION_TYPE]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS,
                                    [ATTR_MESSAGING_DESTINATION_NAME]: batch.queue,
                                    [ATTR_MESSAGING_MESSAGE_ID]: message.id,
                                    'cloudflare.queue.attempts': message.attempts,
                                },
                            }),
                        );
                    },
                    { concurrency, discard: true },
                ),
            );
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
    passThroughOnException,
    telemetry,
    initializer: createIsolateInitializer,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Worker };
