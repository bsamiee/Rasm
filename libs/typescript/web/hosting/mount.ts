import type { Engine } from '@rasm/database/engine';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Problem } from '@rasm/http/message/problem';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { type Array, Config, Context, type Duration, Effect, Filter, Layer, Option, Predicate, Record, Ref, Result, Schema, type Scope, Struct } from 'effect';
import type { Sharding } from 'effect/cluster';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { FindMyWay, Headers, type HttpClient, HttpEffect, HttpMiddleware, HttpRouter, type HttpServer, HttpServerResponse, HttpStatus } from 'effect/http';
import type { KeyValueStore, PersistedQueue } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import type { WorkflowEngine } from 'effect/workflow';
import { App } from '#/app';
import { HostingError } from '#/errors';
import type { Renderer } from '#/html/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = App['env'][string];
type Clustered = Predicate.Refinement.Out<typeof App.clustered>;
type BoundSchemas<TImages extends { readonly input: (...args: never[]) => unknown }> = ReturnType<typeof boundSchemas<TImages>>;
interface Typed<TImages extends { readonly input: (...args: never[]) => unknown }> extends Struct.Lambda {
    (binding: Binding): BoundSchemas<TImages>[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': BoundSchemas<TImages>[this['~lambda.in']['_tag']];
}
type Shared = Renderer | HttpClient.HttpClient | Layer.Success<typeof webCrypto>;
type Options<ReadinessErr = never> = {
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
    readonly renderer?: Parameters<typeof Renderer.make>[1];
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly gracefulShutdownTimeout?: Duration.Input;
    readonly worker?: { readonly disableLogger?: boolean; readonly passThroughOnException?: boolean; readonly flushTimeout?: Duration.Input };
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const STATUSES = {
    Unavailable: 'ServiceUnavailable',
    Unconfigured: 'ServiceUnavailable',
    Missing: 'InternalServerError',
    Invalid: 'InternalServerError',
    Unsupported: 'InternalServerError',
    Limited: 'TooManyRequests',
} as const satisfies Record<HostingError['reason']['_tag'], HttpStatus.Literal>;

// --- [MODELS] --------------------------------------------------------------------------

const boundSchemas = <TImages extends { readonly input: (...args: never[]) => unknown }>() =>
    ({
        Sqlite: Schema.declare((value): value is Layer.Layer<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier | typeof Engine.Search.Identifier, SqlError.SqlError | Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
        Postgres: Schema.Redacted(Schema.String),
        Bucket: Schema.declare((value): value is Layer.Layer<ObjectStorage, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
        Kv: Schema.declare((value): value is Layer.Layer<KeyValueStore.KeyValueStore, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
        Secret: Schema.Redacted(Schema.String),
        Webhook: Schema.Redacted(Schema.String),
        Text: Schema.String,
        Json: Schema.Json,
        Queue: Schema.declare((value): value is Layer.Layer<PersistedQueue.PersistedQueueFactory, SqlError.SqlError | Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
        Workflow: Schema.declare((value): value is Layer.Layer<WorkflowEngine.WorkflowEngine> => Layer.isLayer(value)),
        DurableObject: Schema.declare((value): value is Layer.Layer<Sharding.Sharding | WorkflowEngine.WorkflowEngine | PersistedQueue.PersistedQueueFactory> => Layer.isLayer(value)),
        Images: Schema.declare((value): value is TImages => Predicate.hasProperty(value, 'input') && Predicate.isFunction(value.input), { expected: 'ImagesBinding' }),
        RateLimit: Schema.declare((value): value is (key: string) => Effect.Effect<void, HostingError> => Predicate.isFunction(value)),
    }) as const satisfies Record<Binding['_tag'], Schema.Top>;
const JsonString = Schema.fromJsonString(Schema.Json);
const encodeCacheControl = Schema.encodeEffect(CacheControl);

const webCrypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));

// --- [SERVICES] ------------------------------------------------------------------------

class Untraced extends Context.Service<Untraced, FindMyWay.Router<true>>()('@rasm/web-hosting/mount/Untraced') {}

class Schedules extends Context.Service<Schedules, Ref.Ref<Record.ReadonlyRecord<string, Effect.Effect<void>>>>()('@rasm/web-hosting/mount/Schedules') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const recording = (router: HttpRouter.HttpRouter, routes: FindMyWay.Router<true>, prefix: Option.Option<string>): HttpRouter.HttpRouter => {
    const addAll: HttpRouter.HttpRouter['addAll'] = (added) =>
        Effect.andThen(
            Effect.forEach(added, (route) => Effect.sync(() => routes.all(Option.match(prefix, { onNone: () => route.path, onSome: (held) => HttpRouter.prefixRoute(route, held).path }), true)), { discard: true }),
            router.addAll(added),
        );
    return HttpRouter.HttpRouter.of({
        ...router,
        prefixed: (next) => recording(router.prefixed(next), routes, prefix.pipe(Option.match({ onNone: () => next, onSome: (held) => HttpRouter.prefixPath(next, held) }), Option.some)),
        addAll,
        add: (method, path, handler, options) => addAll([HttpRouter.route(method, path, handler, options)]),
    });
};

const problems = HttpRouter.middleware(
    Problem.middleware((error) => Filter.instanceOf(HostingError)(error).pipe(Result.map((held) => Problem.blank(STATUSES[held.reason._tag])))),
    { global: true },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

class Mount extends Context.Service<
    Mount,
    {
        readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void>;
        readonly purge?: (tags: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<void, HostingError>;
    }
>()('@rasm/web-hosting/mount') {
    // --- [MOUNTING]

    static readonly make =
        <R, RServices, RRouter, ERouter, TImages extends { readonly input: (...args: never[]) => unknown } = never>(
            bindings: (context: { readonly app: App; readonly options: Options<unknown> }) => Effect.Effect<
                {
                    readonly runtime: { readonly [K in 'Sqlite' | 'Bucket' | 'Postgres' as Lowercase<K>]: (variable: string) => Effect.Effect<BoundSchemas<TImages>[K]['Type'], Config.ConfigError | Schema.SchemaError | HostingError> } & {
                        readonly kv?: (variable: string) => Effect.Effect<BoundSchemas<TImages>['Kv']['Type'], Config.ConfigError | Schema.SchemaError | HostingError>;
                        readonly read?: (variable: string) => unknown;
                        readonly images?: (variable: string) => Effect.Effect<TImages, Config.ConfigError | Schema.SchemaError | HostingError>;
                        readonly cluster?: (binding: Clustered, variable: string) => Effect.Effect<BoundSchemas<TImages>[Clustered['_tag']]['Type'], Schema.SchemaError | HostingError>;
                        readonly rateLimit?: (variable: string, declared: Extract<Binding, { readonly _tag: 'RateLimit' }>) => Effect.Effect<BoundSchemas<TImages>['RateLimit']['Type'], Config.ConfigError | Schema.SchemaError | HostingError>;
                    };
                    readonly services: Layer.Layer<Renderer | HttpClient.HttpClient, never, RServices>;
                    readonly router: Layer.Layer<HttpRouter.Request<'Requires', Mount>, ERouter, RRouter | HttpRouter.HttpRouter>;
                },
                HostingError,
                R | Scope.Scope
            >,
        ) =>
        <const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, Err = never, ReadinessErr = never>(
            app: App<E>,
            routes: (
                bound: Schema.Struct<{ readonly [K in keyof E]: BoundSchemas<TImages>[E[K]['_tag']] }>['Type'],
            ) => Layer.Layer<never, Err, Shared | Untraced | Schedules | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown> | HttpRouter.Request.From<'Requires', Shared | Mount>>,
            options: Options<ReadinessErr> = {},
        ) => {
            const draining = Ref.makeUnsafe(false);
            const noContent = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
            const serviceUnavailable = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
            const probe = (options.readiness ?? Effect.void).pipe(Effect.tapError(Effect.logWarning), Effect.match({ onFailure: () => serviceUnavailable, onSuccess: () => noContent }));
            const schemas = boundSchemas<TImages>();
            const hosted = Layer.mergeAll(
                HttpRouter.addAll([HttpRouter.route('GET', App.probes.liveness, noContent), HttpRouter.route('GET', App.probes.readiness, Ref.get(draining).pipe(Effect.flatMap((closing) => (closing ? Effect.succeed(serviceUnavailable) : probe))))]).pipe(
                    Layer.provide(HttpRouter.disableLogger),
                    Layer.provide(Layer.effect(HttpRouter.HttpRouter, Effect.all([HttpRouter.HttpRouter, Untraced]).pipe(Effect.map(([router, held]) => recording(router, held, Option.none()))))),
                ),
                problems,
                app.responses === false ? Layer.empty : HttpRouter.middleware(app.responses.middleware(), { global: true }),
                encodeCacheControl(app.cache.api).pipe(
                    Effect.orDie,
                    Effect.map((header) => HttpRouter.middleware(HttpMiddleware.make(HttpEffect.withPreResponseHandler((_, response) => Effect.succeed(Headers.has(response.headers, 'Cache-Control') ? response : HttpServerResponse.setHeader(response, 'Cache-Control', header)))), { global: true })),
                    Layer.unwrap,
                ),
            );
            return {
                app,
                options,
                draining: Ref.set(draining, true),
                schedules: Layer.effect(Schedules, Ref.make(Record.empty<string, Effect.Effect<void>>())),
                served: Layer.unwrap(
                    Effect.gen(function* () {
                        const { runtime, services, router } = yield* bindings({ app, options: { ...options, renderer: { cacheControl: app.cache.document, ...(app.responses && { responses: app.responses }), ...options.renderer } } });
                        const bound = yield* Effect.all(
                            Record.map(app.env, (binding, variable): Effect.Effect<unknown, Config.ConfigError | Schema.SchemaError | HostingError> => {
                                const unsupported = Effect.fail(HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`));
                                const cluster = (clustered: Clustered) => runtime.cluster?.(clustered, variable) ?? unsupported;
                                return App.Binding.$match(binding, {
                                    Sqlite: () => runtime.sqlite(variable),
                                    Bucket: () => runtime.bucket(variable),
                                    Postgres: () => runtime.postgres(variable),
                                    Kv: () => runtime.kv?.(variable) ?? unsupported,
                                    Secret: () => Config.Redacted(variable),
                                    Webhook: () => Config.Redacted(variable),
                                    Text: ({ value }) => Config.String(variable).pipe(Config.withDefault(value)),
                                    Json: ({ value }) => (runtime.read === undefined ? Config.schema(JsonString, variable).pipe(Config.withDefault(value)) : Effect.succeed(runtime.read(variable) ?? value)),
                                    Queue: cluster,
                                    Workflow: cluster,
                                    DurableObject: cluster,
                                    Images: () => (runtime.images?.(variable) ?? unsupported).pipe(Effect.map((image): unknown => image)),
                                    RateLimit: (declared) => runtime.rateLimit?.(variable, declared) ?? unsupported,
                                });
                            }),
                            { concurrency: 'unbounded' },
                        ).pipe(
                            Effect.flatMap(
                                Schema.decodeUnknownEffect(
                                    Schema.Struct(
                                        Struct.map(
                                            app.env,
                                            Struct.lambda<Typed<TImages>>((binding) => schemas[binding._tag]),
                                        ),
                                    ),
                                ),
                            ),
                        );
                        const provided = Layer.mergeAll(
                            services,
                            webCrypto,
                            HttpRouter.RouterConfig.pipe(
                                Effect.map((config) => FindMyWay.make<true>(config)),
                                Layer.effect(Untraced),
                            ),
                        );
                        return Layer.effect(
                            HttpMiddleware.TracerDisabledWhen,
                            Effect.all([HttpMiddleware.TracerDisabledWhen, Untraced]).pipe(
                                Effect.map(
                                    ([existing, held]) =>
                                        (request) =>
                                            existing(request) || Predicate.isNotUndefined(held.find(request.method, request.url)),
                                ),
                            ),
                        ).pipe(Layer.provideMerge(hosted.pipe(Layer.merge(routes(bound)))), HttpRouter.provideRequest(provided), Layer.provide(provided), Layer.provide(router));
                    }),
                ),
            };
        };

    // --- [SCHEDULES]

    static readonly schedule = Effect.fnUntraced(function* <A, E, R>(name: string, task: Effect.Effect<A, E, R>) {
        const [registry, services] = yield* Effect.all([Schedules, Effect.context<Exclude<R, Scope.Scope>>()]);
        yield* Ref.update(registry, Record.set(name, task.pipe(Effect.scoped, Effect.provide(services), Effect.ignore({ log: 'Error' }), Effect.annotateLogs({ 'schedule.name': name }), Effect.withSpan(`schedule ${name}`))));
    });

    static readonly trigger = (names: Iterable<string>) =>
        Schedules.pipe(
            Effect.flatMap(Ref.get),
            Effect.flatMap((tasks) => Effect.forEach(names, (name) => Option.getOrElse(Record.get(tasks, name), () => Effect.fail(HostingError.of({ _tag: 'Missing' }, `schedules.${name}`))), { concurrency: 'unbounded', discard: true })),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mount };
