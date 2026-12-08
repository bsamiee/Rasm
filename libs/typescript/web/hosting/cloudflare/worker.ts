import { layer } from '@effect/platform-cloudflare/CloudflareTracer';
import { ATTR_FAAS_CRON, ATTR_FAAS_INVOCATION_START_TIME, ATTR_FAAS_TRIGGER, ATTR_MESSAGING_DESTINATION_NAME, ATTR_MESSAGING_MESSAGE_ID, ATTR_MESSAGING_OPERATION_TYPE, FAAS_TRIGGER_VALUE_TIMER, MESSAGING_OPERATION_TYPE_VALUE_PROCESS } from '@opentelemetry/semantic-conventions/incubating';
import type { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { Clock, ConfigProvider, Context, DateTime, Deferred, Duration, Effect, Exit, Function, Layer, Option, Predicate, Record, References, Scheduler, Schema, Scope, Stream } from 'effect';
import { FetchHttpClient, HttpEffect, HttpMiddleware, HttpRouter, HttpServer, type HttpServerRequest, type HttpServerResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { KeyValueStore } from 'effect/persistence';

// --- [SERVICES] ------------------------------------------------------------------------

class Execution extends Context.Service<Execution, ExecutionContext>()('@rasm/web-hosting/cloudflare/worker/Execution') {}

class Env extends Context.Service<Env, Cloudflare.Env>()('@rasm/web-hosting/cloudflare/worker/Env') {}

class Pending extends Context.Service<Pending, Set<Promise<unknown>>>()('@rasm/web-hosting/cloudflare/worker/Pending') {}

class FetchHandler extends Context.Service<FetchHandler, ReturnType<typeof HttpEffect.toWebHandler>>()('@rasm/web-hosting/cloudflare/worker/FetchHandler') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RUNTIME]

const SYNC = Context.make(Scheduler.Scheduler, new Scheduler.MixedScheduler('sync'));

// --- [CONFIG]

const configFor = Function.memoize((env: Cloudflare.Env) => {
    const bindings: Record.ReadonlyRecord<string, unknown> = { ...env };
    const secrets = Record.filter(bindings, (value): value is SecretsStoreSecret => Predicate.hasProperty(value, 'get') && Predicate.isFunction(value.get) && value.get.length === 0 && ['put', 'head', 'delete', 'list', 'idFromName', 'create', 'fetch', 'connect', 'send', 'prepare'].every((member) => !(member in value)));
    return ConfigProvider.fromEnvRecord(Record.filter(bindings, Predicate.isString)).pipe(
        ConfigProvider.orElse(ConfigProvider.fromUnknown(Record.filter(bindings, (value) => Predicate.isNumber(value) || Predicate.isBoolean(value) || (Predicate.isObjectOrArray(value) && [Object.prototype, Array.prototype, null].includes(Reflect.getPrototypeOf(value)))))),
        ConfigProvider.orElse(
            ConfigProvider.make((path) => {
                const key = path.join('_');
                return Option.match(Record.get(secrets, key), {
                    onNone: () => Effect.undefined,
                    onSome: (secret) => Effect.tryPromise({ try: () => secret.get(), catch: (cause) => new ConfigProvider.SourceError({ message: `Failed to read Secrets Store binding ${key}`, cause }) }).pipe(Effect.map(ConfigProvider.makeValue)),
                });
            }),
        ),
    );
});
const ENV_CONFIG = ConfigProvider.make((path) => Effect.withFiber((fiber) => fiber.context.pipe(Context.getUnsafe(Env), configFor).load(path)));

// --- [KV]

const kvError = (fields: { readonly method: string; readonly key?: string }) => (cause: unknown) => new KeyValueStore.KeyValueStoreError({ ...fields, message: `KV ${Record.values<string, string>(fields).join(' ')} failed`, cause });

// --- [COMPOSITION] ---------------------------------------------------------------------

const createWorker = <R, E, AF = never, EF = never, HE = never, HGE = never, ES = never, EQ = never, S extends Schema.Decoder<unknown, R> = Schema.Decoder<unknown, never>, ET = never, EE = never>(
    services: Layer.Layer<R, E, Env>,
    handlers: {
        readonly fetch?: Layer.Layer<AF, EF, R | Env | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Requires', R | Execution | Env> | HttpRouter.Request<'GlobalRequires', R | Execution | Env> | HttpRouter.Request<'Error', HE> | HttpRouter.Request<'GlobalError', HGE>>;
        readonly fetchMiddleware?: <FE, FR>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, FE, FR>) => Effect.Effect<HttpServerResponse.HttpServerResponse, FE, FR | HttpServerRequest.HttpServerRequest>;
        readonly disableLogger?: boolean;
        readonly passThroughOnException?: boolean;
        readonly flushTimeout?: Duration.Input;
        readonly scheduled?: (controller: ScheduledController) => Effect.Effect<unknown, ES, R | Execution | Env | Scope.Scope>;
        readonly queue?: {
            readonly schema: S;
            readonly work: (body: S['Type'], delivery: Pick<Message, 'id' | 'attempts' | 'timestamp'> & { readonly queue: string; readonly retry: (options?: QueueRetryOptions) => void; readonly ack: () => void }) => Effect.Effect<unknown, EQ, R | Execution | Env | Scope.Scope>;
            readonly concurrency?: number;
            readonly onDecodeError?: (error: Schema.SchemaError, message: Message) => Effect.Effect<void, EQ, R | Execution | Env | Scope.Scope>;
        };
        readonly tail?: (events: readonly TraceItem[]) => Effect.Effect<unknown, ET, R | Execution | Env | Scope.Scope>;
        readonly email?: (message: ForwardableEmailMessage) => Effect.Effect<unknown, EE, R | Execution | Env | Scope.Scope>;
    },
): ExportedHandler<Cloudflare.Env> => {
    const { scheduled, queue, tail, email } = handlers;
    const graph = Layer.effect(
        FetchHandler,
        Effect.gen(function* () {
            const router = yield* Deferred.make<Context.Context<never>>();
            const routes = yield* HttpRouter.use(() => Effect.contextWith((context: Context.Context<never>) => Deferred.succeed(router, context))).pipe(Layer.provideMerge(handlers.fetch ?? Layer.empty), Layer.provide(HttpServer.layerServices), HttpRouter.toHttpEffect);
            const served = handlers.fetchMiddleware?.(routes) ?? routes;
            const app = Effect.gen(function* () {
                const { promise, resolve } = Promise.withResolvers<void>();
                (yield* Pending).add(promise);
                yield* Effect.addFinalizer(() => Effect.sync(resolve));
                return yield* served;
            });
            return HttpEffect.toWebHandlerWith<never, Effect.Services<typeof app>, never>(yield* Deferred.await(router))(app, handlers.disableLogger === true ? HttpMiddleware.baggage : Function.flow(HttpMiddleware.logger, HttpMiddleware.baggage));
        }),
    ).pipe(Layer.provideMerge(services));
    type Isolate = Context.Context<Layer.Success<typeof graph> | Env>;
    const state: { ready?: Isolate; attempt?: { readonly deadline: bigint; readonly built: Promise<Exit.Exit<Isolate, Layer.Error<typeof graph>>> } } = {};
    const acquire = (env: Cloudflare.Env): Effect.Effect<Isolate, Layer.Error<typeof graph>> =>
        Effect.flatMap(Clock.monotonicTimeNanos, (now) => {
            const { ready, attempt } = state;
            if (ready !== undefined) {
                return Effect.succeed(ready);
            }
            if (attempt !== undefined && attempt.deadline > now) {
                return Effect.flatten(Effect.promise(() => attempt.built)).pipe(Effect.timeoutOrElse({ duration: Duration.nanos(attempt.deadline - now), orElse: () => acquire(env) }));
            }
            const started = {
                deadline: now + Duration.toNanosUnsafe(Duration.seconds(15)),
                built: Effect.gen(function* () {
                    const scope = yield* Scope.make();
                    const context = yield* graph.pipe(
                        Layer.provideMerge(Layer.mergeAll(Layer.succeedContext(SYNC), Layer.succeed(Env, env), ConfigProvider.layer(ENV_CONFIG))),
                        Layer.buildWithScope(scope),
                        Effect.onError((cause) => Scope.close(scope, Exit.failCause(cause))),
                    );
                    state.ready ??= context;
                    if (state.ready !== context) {
                        yield* Scope.close(scope, Exit.void);
                    }
                    return state.ready;
                }).pipe(Effect.runPromiseExitWith(SYNC)),
            };
            state.attempt = started;
            return Effect.flatten(Effect.promise(() => started.built)).pipe(
                Effect.onError(() =>
                    Effect.sync(() => {
                        if (state.attempt === started) {
                            delete state.attempt;
                        }
                    }),
                ),
            );
        });
    const invoke = <A, EI>(env: Cloudflare.Env, execution: ExecutionContext, effect: Effect.Effect<A, EI, Layer.Success<typeof graph> | Execution | Env | Pending | Scope.Scope>): Promise<A> =>
        Effect.gen(function* () {
            const pending = new Set<Promise<unknown>>();
            const invocation = (yield* acquire(env)).pipe(Context.add(Execution, execution), Context.add(Env, env), Context.add(Pending, pending));
            const scope = yield* Scope.make('parallel');
            const exit = yield* effect.pipe(Scope.provide(scope), Effect.provideContext(invocation), Effect.exit);
            execution.waitUntil(
                Effect.promise(() => Promise.allSettled(pending)).pipe(
                    Effect.repeat({ until: (settled) => settled.length === pending.size }),
                    Effect.andThen(Scope.close(scope, exit)),
                    Effect.andThen(
                        invocation.pipe(
                            Context.getOption(OtlpExporter.Flusher),
                            Option.map(({ flush }) => Effect.timeoutOption(flush, handlers.flushTimeout ?? Duration.seconds(5))),
                            Effect.transposeOption,
                        ),
                    ),
                    Effect.ignoreCause({ log: 'Error' }),
                    Effect.runPromiseWith(invocation),
                ),
            );
            return yield* exit;
        }).pipe(Effect.runPromiseWith(SYNC));
    return {
        ...(handlers.fetch && {
            fetch: (request, env, execution) => {
                if (handlers.passThroughOnException === true) {
                    execution.passThroughOnException();
                }
                return invoke(
                    env,
                    execution,
                    Effect.gen(function* () {
                        const handle = yield* FetchHandler;
                        const context = yield* Effect.context<Execution | Env | Pending>();
                        return yield* Effect.promise(() => handle(request, Context.pick(Execution, Env, Pending, References.CurrentLogAnnotations)(context)));
                    }).pipe(Effect.annotateLogs(Record.getSomes({ cfRay: Option.fromNullishOr(request.headers.get('cf-ray')) }))),
                );
            },
        }),
        ...(scheduled && {
            scheduled: (controller, env, execution) =>
                invoke(
                    env,
                    execution,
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
                ),
        }),
        ...(queue && {
            queue: (batch, env, execution) =>
                invoke(
                    env,
                    execution,
                    Effect.forEach(
                        batch.messages,
                        (message) =>
                            Schema.decodeUnknownEffect(queue.schema)(message.body).pipe(
                                Effect.matchEffect({
                                    onFailure: (error) => Effect.logError(error).pipe(Effect.andThen(Effect.scoped(queue.onDecodeError?.(error, message) ?? Effect.sync(() => message.ack())))),
                                    onSuccess: (body) => queue.work(body, { id: message.id, attempts: message.attempts, timestamp: message.timestamp, queue: batch.queue, ack: () => message.ack(), retry: (options) => message.retry(options) }).pipe(Effect.scoped, Effect.andThen(Effect.sync(() => message.ack()))),
                                }),
                                Effect.catchCause((cause) => Effect.logError(cause).pipe(Effect.andThen(Effect.sync(() => message.retry())))),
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
                        { concurrency: queue.concurrency ?? 4, discard: true },
                    ),
                ),
        }),
        ...(tail && { tail: (events, env, execution) => invoke(env, execution, Effect.suspend(() => tail(events)).pipe(Effect.withSpan('tail'), Effect.asVoid)) }),
        ...(email && { email: (message, env, execution) => invoke(env, execution, Effect.suspend(() => email(message)).pipe(Effect.withSpan('email'), Effect.asVoid)) }),
    };
};

const Worker = Object.assign(createWorker, {
    Execution,
    Env,
    waitUntil: Effect.fnUntraced(function* <A, E, R = never>(effect: Effect.Effect<A, E, R | Execution | Scope.Scope>) {
        const services = yield* Effect.context<Exclude<R, Scope.Scope> | Execution>();
        const task = effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }), Effect.runPromiseWith(services));
        Context.getOrUndefined(services, Pending)?.add(task);
        Context.get(services, Execution).waitUntil(task);
    }),
    telemetry: (options?: Omit<Parameters<typeof OtlpTelemetry.layerFromConfig>[0], 'runtimeMetrics'>) =>
        Layer.unwrap(Effect.promise(() => import('@rasm/telemetry/otlp')).pipe(Effect.map((otlp) => otlp.OtlpTelemetry.layerFromConfig({ ...options, runtimeMetrics: false })))).pipe(Layer.provideMerge(Layer.merge(layer, FetchHttpClient.layer))),
    kv: (namespace: KVNamespace) => {
        const listKeys = (method: string, options?: KVNamespaceListOptions) =>
            Stream.paginate<string | null, string, KeyValueStore.KeyValueStoreError>(null, (cursor) =>
                Effect.tryPromise({ try: () => namespace.list({ ...options, cursor }), catch: kvError({ method }) }).pipe(Effect.map((page) => [page.keys.map(({ name }) => name), page.list_complete ? Option.none() : Option.liftPredicate(page.cursor, (next) => next !== '' && next !== cursor)] as const)),
            );
        const deleteKeys = (method: string, options?: KVNamespaceListOptions) =>
            listKeys(method, options).pipe(
                Stream.mapEffect((key) => Effect.tryPromise({ try: () => namespace.delete(key), catch: kvError({ method, key }) }), { concurrency: 10 }),
                Stream.runDrain,
            );
        return Layer.succeed(
            KeyValueStore.KeyValueStore,
            KeyValueStore.make({
                get: (key) => Effect.tryPromise({ try: () => namespace.get(key, 'text'), catch: kvError({ method: 'get', key }) }).pipe(Effect.map((value) => value ?? undefined)),
                getUint8Array: (key) => Effect.tryPromise({ try: () => namespace.get(key, 'arrayBuffer'), catch: kvError({ method: 'getUint8Array', key }) }).pipe(Effect.map((value) => (value === null ? undefined : new Uint8Array(value)))),
                set: (key, value) => Effect.tryPromise({ try: () => namespace.put(key, value), catch: kvError({ method: 'set', key }) }),
                remove: (key) => Effect.tryPromise({ try: () => namespace.delete(key), catch: kvError({ method: 'remove', key }) }),
                keys: Stream.runCollect(listKeys('keys')),
                isEmpty: Stream.runHead(listKeys('isEmpty', { limit: 1 })).pipe(Effect.map(Option.isNone)),
                size: Stream.runCount(listKeys('size')),
                clear: deleteKeys('clear'),
                clearPrefix: (prefix) => deleteKeys('clearPrefix', { prefix }),
            }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Worker };
