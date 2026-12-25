import type { Engine } from '@rasm/database/engine';
import { CacheControl } from '@rasm/http/message/cache-control';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { type Array, Config, Context, type Duration, Effect, Layer, Option, Predicate, Record, Ref, Schema, type Scope, Struct } from 'effect';
import type { Sharding } from 'effect/cluster';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Headers, type HttpClient, HttpEffect, HttpMiddleware, HttpRouter, type HttpServer, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import type { KeyValueStore, PersistedQueue } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import type { WorkflowEngine } from 'effect/workflow';
import { App } from '#/app';
import { HostingError } from '#/errors';
import type { HtmlRenderer } from '#/html/renderer';

const probePaths: ReadonlySet<string> = new Set(Record.values(App.probes));

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = App['env'][string];
type BoundSchemas<TImages> = ReturnType<typeof boundSchemas<TImages>>;
type StorageError = SqlError.SqlError | Config.ConfigError | Schema.SchemaError;
interface BoundSchemaLambda<TImages> extends Struct.Lambda {
    (binding: Binding): BoundSchemas<TImages>[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': BoundSchemas<TImages>[this['~lambda.in']['_tag']];
}
type RequestServices = HtmlRenderer | HttpClient.HttpClient | Layer.Success<typeof webCrypto>;
type Options<ReadinessErr = never> = {
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
    readonly renderer?: Parameters<typeof HtmlRenderer.make>[1];
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly worker?: { readonly disableLogger?: boolean; readonly passThroughOnException?: boolean; readonly flushTimeout?: Duration.Input };
};

class WebHostState extends Context.Service<WebHostState, { readonly draining: Ref.Ref<boolean>; readonly schedules: Ref.Ref<Record.ReadonlyRecord<string, Effect.Effect<void>>> }>()('@rasm/web-hosting/host/WebHostState') {}

class WebHost extends Context.Service<WebHost, { readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void>; readonly purge?: (tags: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<void, HostingError> }>()('@rasm/web-hosting/host/WebHost') {
    static readonly make =
        <R, RServices, RRouter, ERouter, TImages = never>(
            runtime: (context: {
                readonly app: App;
                readonly options: Options<unknown>;
            }) => Effect.Effect<
                {
                    readonly bindings: (
                        variable: string,
                    ) => { readonly [K in Exclude<Binding['_tag'], 'Images'>]?: (binding: Extract<Binding, { readonly _tag: K }>) => Effect.Effect<BoundSchemas<TImages>[K]['Type'], Config.ConfigError | Schema.SchemaError | HostingError> } & { readonly Images?: () => Effect.Effect<TImages, HostingError> };
                    readonly services: Layer.Layer<HtmlRenderer | HttpClient.HttpClient, never, RServices>;
                    readonly router: Layer.Layer<HttpRouter.Request<'Requires', WebHost>, ERouter, RRouter | HttpRouter.HttpRouter>;
                },
                HostingError,
                R | Scope.Scope
            >,
        ) =>
        <const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, Err = never, ReadinessErr = never>(
            app: App<E>,
            routes: (
                bound: Schema.Struct<{ readonly [K in keyof E]: BoundSchemas<TImages>[E[K]['_tag']] }>['Type'],
            ) => Layer.Layer<never, Err, RequestServices | WebHostState | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown> | HttpRouter.Request.From<'Requires', RequestServices | WebHost>>,
            options: Options<ReadinessErr> = {},
        ) => {
            const noContent = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
            const serviceUnavailable = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
            const probe = (options.readiness ?? Effect.void).pipe(Effect.tapError(Effect.logWarning), Effect.match({ onFailure: () => serviceUnavailable, onSuccess: () => noContent }));
            const schemas = boundSchemas<TImages>();
            return {
                app,
                options,
                state: Layer.effect(WebHostState, Effect.all({ draining: Ref.make(false), schedules: Ref.make(Record.empty<string, Effect.Effect<void>>()) })),
                appLayer: Layer.unwrap(
                    Effect.gen(function* () {
                        const { draining } = yield* WebHostState;
                        const { bindings, services, router } = yield* runtime({ app, options: { ...options, renderer: { cacheControl: app.cache.document, ...(app.responses && { responses: app.responses }), ...options.renderer } } });
                        const bound = yield* Effect.all(
                            Record.map(app.env, (binding, variable): Effect.Effect<unknown, Config.ConfigError | Schema.SchemaError | HostingError> =>
                                App.Binding.$match(binding, {
                                    ...Struct.Record(Struct.keys(schemas), () => HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`)),
                                    Secret: () => Config.Redacted(variable),
                                    Webhook: () => Config.Redacted(variable),
                                    Text: ({ value }) => Config.String(variable).pipe(Config.withDefault(value)),
                                    Json: ({ value }) => Config.schema(JsonString, variable).pipe(Config.withDefault(value)),
                                    ...bindings(variable),
                                }),
                            ),
                            { concurrency: 'unbounded' },
                        ).pipe(
                            Effect.flatMap(
                                Schema.decodeUnknownEffect(
                                    Schema.Struct(
                                        Struct.map(
                                            app.env,
                                            Struct.lambda<BoundSchemaLambda<TImages>>((binding) => schemas[binding._tag]),
                                        ),
                                    ),
                                ),
                            ),
                        );
                        const hosted = Layer.mergeAll(
                            HttpRouter.addAll([HttpRouter.route('GET', App.probes.liveness, noContent), HttpRouter.route('GET', App.probes.readiness, Ref.get(draining).pipe(Effect.flatMap((closing) => (closing ? Effect.succeed(serviceUnavailable) : probe))))]).pipe(Layer.provide(HttpRouter.disableLogger)),
                            app.responses === false ? Layer.empty : HttpRouter.middleware(app.responses.middleware(), { global: true }),
                            encodeCacheControl(app.cache.api).pipe(
                                Effect.orDie,
                                Effect.map((header) => HttpRouter.middleware(HttpMiddleware.make(HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(Headers.has(response.headers, 'Cache-Control') ? response : HttpServerResponse.setHeader(response, 'Cache-Control', header)))), { global: true })),
                                Layer.unwrap,
                            ),
                        );
                        const provided = Layer.merge(services, webCrypto);
                        return untracedProbes.pipe(Layer.provideMerge(Layer.merge(hosted, routes(bound))), HttpRouter.provideRequest(provided), Layer.provide(provided), Layer.provide(router));
                    }),
                ),
            };
        };

    static readonly schedule = Effect.fnUntraced(function* <A, E, R>(name: string, task: Effect.Effect<A, E, R>) {
        const [{ schedules }, services] = yield* Effect.all([WebHostState, Effect.context<Exclude<R, Scope.Scope>>()]);
        yield* Ref.update(schedules, Record.set(name, task.pipe(Effect.scoped, Effect.provide(services), Effect.ignore({ log: 'Error' }), Effect.annotateLogs({ 'schedule.name': name }), Effect.withSpan(`schedule ${name}`))));
    });

    static readonly trigger = (names: Iterable<string>) =>
        WebHostState.use(({ schedules }) => Ref.get(schedules)).pipe(Effect.flatMap((tasks) => Effect.forEach(names, (name) => Option.getOrElse(Record.get(tasks, name), () => HostingError.of({ _tag: 'Missing' }, `schedules.${name}`)), { concurrency: 'unbounded', discard: true })));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const JsonString = Schema.fromJsonString(Schema.Json);

const encodeCacheControl = Schema.encodeEffect(CacheControl);

const layerOf = <A, E>() => Schema.declare((value): value is Layer.Layer<A, E> => Layer.isLayer(value));

const boundSchemas = <TImages>() =>
    ({
        Sqlite: layerOf<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier | typeof Engine.Search.Identifier, StorageError>(),
        Postgres: Schema.Redacted(Schema.String),
        Bucket: layerOf<ObjectStorage, Config.ConfigError | Schema.SchemaError>(),
        Kv: layerOf<KeyValueStore.KeyValueStore, StorageError>(),
        Secret: Schema.Redacted(Schema.String),
        Webhook: Schema.Redacted(Schema.String),
        Text: Schema.String,
        Json: Schema.Json,
        Queue: layerOf<PersistedQueue.PersistedQueueFactory, StorageError>(),
        Workflow: layerOf<WorkflowEngine.WorkflowEngine, StorageError>(),
        DurableObject: layerOf<Sharding.Sharding | WorkflowEngine.WorkflowEngine | PersistedQueue.PersistedQueueFactory, StorageError>(),
        Images: Schema.declare((value): value is TImages => Predicate.hasProperty(value, 'input') && Predicate.isFunction(value.input), { expected: 'ImagesBinding' }),
        RateLimit: Schema.declare((value): value is (key: string) => Effect.Effect<void, HostingError> => Predicate.isFunction(value)),
    }) as const satisfies Record<Binding['_tag'], Schema.Top>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const untracedProbes = Layer.effect(
    HttpMiddleware.TracerDisabledWhen,
    HttpMiddleware.TracerDisabledWhen.useSync((stated) => (request: HttpServerRequest.HttpServerRequest) => stated(request) || Option.exists(HttpServerRequest.toURL(request), ({ pathname }) => probePaths.has(pathname))),
);

const webCrypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebHost, WebHostState };
