import type { SqlDialect } from '@rasm/database/sql-dialect';
import { ResponsePolicy } from '@rasm/http/policy/response';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { type Array, Config, Context, type Cron, type Duration, Effect, Layer, Option, Predicate, Record, Ref, Schema, type Scope, Struct } from 'effect';
import type { Sharding } from 'effect/cluster';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Headers, type HttpClient, HttpEffect, HttpMiddleware, HttpRouter, type HttpServer, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import type { KeyValueStore, PersistedQueue } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import type { WorkflowEngine } from 'effect/workflow';
import { App } from '#/app';
import { Reserved } from '#/app/reserved';
import { Identity } from '#/auth/identity';
import type { RequireAllowed } from '#/auth/require-allowed';
import type { RequireSignedIn } from '#/auth/require-signed-in';
import { HostingError } from '#/errors';
import { WebHostState } from '#/host/state';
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

type Requirements = RequestServices | WebHostState | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown> | HttpRouter.Request.From<'Requires', RequestServices | WebHost>;
type Access = Identity | RequireSignedIn | RequireAllowed;
type Declared<A> = [A] extends [undefined] ? never : Access;
type Schedule = <B, X, R>(task: Effect.Effect<B, X, R>) => Effect.Effect<void, never, WebHostState | Exclude<R, Scope.Scope>>;

class WebHost extends Context.Service<WebHost, { readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void>; readonly purge: (tags: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<void, HostingError> }>()('@rasm/web-hosting/host/WebHost') {
    static readonly runtime =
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
        <const E extends App['env'], const A extends App['access'], const S extends App['schedules'], Err = never, ReadinessErr = never>(
            app: App<E, A, S>,
            routes: (bound: Schema.Struct<{ readonly [K in keyof E]: BoundSchemas<TImages>[E[K]['_tag']] }>['Type'], schedules: Record.ReadonlyRecord<keyof S & string, Schedule>) => Layer.Layer<never, Err, Requirements | Declared<A> | HttpRouter.Request.From<'Requires', Declared<A>>>,
            options: Options<ReadinessErr> = {},
        ) => {
            const noContent = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
            const serviceUnavailable = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
            const probe = (options.readiness ?? Effect.void).pipe(Effect.tapError(Effect.logWarning), Effect.match({ onFailure: () => serviceUnavailable, onSuccess: () => noContent }));
            const schemas = boundSchemas<TImages>();
            return {
                app,
                options,
                state: WebHostState.layer,
                appLayer: Layer.unwrap(
                    Effect.gen(function* () {
                        const { draining } = yield* WebHostState;
                        const { bindings, services, router } = yield* runtime({ app, options: { ...options, renderer: { cacheControl: app.cache.document, ...(app.responses && { responses: app.responses }), ...options.renderer } } });
                        const bound = yield* Effect.all(
                            Record.map(app.env, (binding, variable): Effect.Effect<unknown, Config.ConfigError | Schema.SchemaError | HostingError> =>
                                App.Binding.$match(binding, {
                                    ...Struct.Record(Struct.keys(schemas), () => HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`)),
                                    Secret: () => Config.Redacted(variable),
                                    Webhook: ({ path }) => Effect.map(Config.Redacted(variable), (secret) => ({ path, secret })),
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
                            app.responses === false ? Layer.empty : ResponsePolicy.layer(app.responses),
                            HttpRouter.middleware(HttpMiddleware.make(HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(Headers.has(response.headers, 'Cache-Control') ? response : HttpServerResponse.setHeader(response, 'Cache-Control', app.cache.api.header)))), { global: true }),
                        );
                        const provided = Layer.merge(services, webCrypto);
                        const identity = Identity.layer(app.access ?? { allowedEmails: [] }, { development: yield* Config.Boolean(Reserved.variables.development).pipe(Config.withDefault(false)) });
                        const application: Layer.Layer<never, Err, Requirements | Access | HttpRouter.Request.From<'Requires', Access>> = routes(
                            bound,
                            Record.map<keyof S & string, Cron.Cron, Schedule>(app.schedules, (_, name) => (task) => schedule(name, task)),
                        );
                        const signed = application.pipe(HttpRouter.provideRequest(identity), Layer.provideMerge(identity));
                        const scheduled = Layer.tap(signed, () => WebHostState.use(({ schedules }) => Ref.get(schedules)).pipe(Effect.flatMap((tasks) => Effect.forEach(Record.keys(app.schedules), (name) => task(tasks, name), { discard: true }))));
                        return untracedProbes.pipe(Layer.provideMerge(Layer.merge(hosted, scheduled)), HttpRouter.provideRequest(provided), Layer.provide(provided), Layer.provide(router));
                    }),
                ),
            };
        };

    static readonly trigger = (names: Iterable<string>) => WebHostState.use(({ schedules }) => Ref.get(schedules)).pipe(Effect.flatMap((tasks) => Effect.forEach(names, (name) => Effect.flatten(task(tasks, name)), { concurrency: 'unbounded', discard: true })));

    static readonly drain = WebHostState.use(({ draining }) => Ref.set(draining, true));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const task = (tasks: Record.ReadonlyRecord<string, Effect.Effect<void>>, name: string) => Effect.fromOption(Record.get(tasks, name), () => HostingError.of({ _tag: 'Missing' }, `schedules.${name}`));

const schedule = Effect.fnUntraced(function* <A, E, R>(name: string, work: Effect.Effect<A, E, R>) {
    const [{ schedules }, services] = yield* Effect.all([WebHostState, Effect.context<Exclude<R, Scope.Scope>>()]);
    yield* Ref.update(schedules, Record.set(name, work.pipe(Effect.scoped, Effect.provide(services), Effect.ignore({ log: 'Error' }), Effect.annotateLogs({ 'schedule.name': name }), Effect.withSpan(`schedule ${name}`))));
});

const JsonString = Schema.fromJsonString(Schema.Json);
const BoundWebhook = Schema.Struct({ path: Schema.TemplateLiteral(['/', Schema.String]), secret: Schema.Redacted(Schema.String) });

const layerOf = <A, E>() => Schema.declare((value): value is Layer.Layer<A, E> => Layer.isLayer(value));

const boundSchemas = <TImages>() =>
    ({
        Sqlite: layerOf<SqlDialect<'writes' | 'search'> | SqlClient.SqlClient, StorageError>(),
        Postgres: Schema.Redacted(Schema.String),
        Bucket: layerOf<ObjectStorage, Config.ConfigError | Schema.SchemaError>(),
        Kv: layerOf<KeyValueStore.KeyValueStore, StorageError>(),
        Secret: Schema.Redacted(Schema.String),
        Webhook: BoundWebhook,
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

export { WebHost };
