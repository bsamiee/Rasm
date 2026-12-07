import type { Engine } from '@rasm/database/engine';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { Array, Config, Context, type Duration, Effect, Layer, Option, Record, Ref, Schema, type Scope, Struct } from 'effect';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { type HttpClient, HttpMiddleware, HttpRouter, type HttpServer, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { OtlpProxy, PrometheusMetrics } from 'effect/observability';
import type { KeyValueStore } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import { WebApp } from '#/app';
import { Identity } from '#/auth/identity';
import { HostingError } from '#/errors';
import type { Renderer } from '#/html/renderer';
import { Security } from '#/http/security';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = WebApp['env'][string];
interface Typed extends Struct.Lambda {
    (binding: Binding): (typeof Bound)[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': (typeof Bound)[this['~lambda.in']['_tag']];
}
type Shared = Renderer | HttpClient.HttpClient | Layer.Success<typeof webCrypto> | Identity | Layer.Success<typeof Identity.requireSignedInLayer | typeof Identity.requireAllowedLayer>;
type Options<ReadinessErr = never> = {
    readonly development?: boolean;
    readonly security?: Parameters<typeof Security.headers>[0] | false;
    readonly cors?: Parameters<typeof HttpRouter.cors>[0];
    readonly otlpProxy?: NonNullable<Parameters<typeof OtlpProxy.layerFromConfig>[0]>;
    readonly prometheus?: NonNullable<Parameters<typeof PrometheusMetrics.layerHttp>[0]>;
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
    readonly renderer?: Parameters<typeof Renderer.fromFetcher>[1];
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly gracefulShutdownTimeout?: Duration.Input;
    readonly worker?: { readonly disableLogger?: boolean; readonly passThroughOnException?: boolean; readonly flushTimeout?: Duration.Input };
};

// --- [MODELS] --------------------------------------------------------------------------

const Bound = {
    Sqlite: Schema.declare((value): value is Layer.Layer<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier | typeof Engine.Search.Identifier, SqlError.SqlError | Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Postgres: Schema.Redacted(Schema.String),
    Bucket: Schema.declare((value): value is Layer.Layer<ObjectStorage, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Kv: Schema.declare((value): value is Layer.Layer<KeyValueStore.KeyValueStore, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Secret: Schema.Redacted(Schema.String),
    Text: Schema.String,
    Json: Schema.Json,
} as const satisfies Record<Binding['_tag'], Schema.Top>;
const JsonString = Schema.fromJsonString(Schema.Json);

const webCrypto = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));

// --- [SERVICES] ------------------------------------------------------------------------

class BackgroundTasks extends Context.Service<BackgroundTasks, { readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void> }>()('@rasm/web-hosting/http/mount/BackgroundTasks') {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const mount = Object.assign(
    <R, RServices, RRouter, ERouter>(
        bindings: (context: { readonly app: WebApp; readonly options: Options<unknown> }) => Effect.Effect<
            {
                readonly runtime: { readonly [K in 'Sqlite' | 'Bucket' | 'Postgres' as Lowercase<K>]: (variable: string) => Effect.Effect<(typeof Bound)[K]['Type'], Config.ConfigError | Schema.SchemaError | HostingError> } & {
                    readonly kv?: (variable: string) => Effect.Effect<(typeof Bound)['Kv']['Type'], Config.ConfigError | Schema.SchemaError | HostingError>;
                    readonly json?: (variable: string) => unknown;
                };
                readonly services: Layer.Layer<Renderer | HttpClient.HttpClient, never, RServices>;
                readonly router: Layer.Layer<HttpRouter.Request<'Requires', BackgroundTasks>, ERouter, RRouter | HttpRouter.HttpRouter>;
            },
            HostingError,
            R | Scope.Scope
        >,
    ) =>
        <const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, Err = never, ReadinessErr = never>(
            app: WebApp<E>,
            routes: (
                bound: Schema.Struct<{ readonly [K in keyof E]: (typeof Bound)[E[K]['_tag']] }>['Type'],
            ) => Layer.Layer<never, Err, Shared | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown> | HttpRouter.Request.From<'Requires', Shared | BackgroundTasks>>,
            options: Options<ReadinessErr> = {},
        ) => {
            const draining = Ref.makeUnsafe(false);
            const authServices = Layer.mergeAll(Identity.requireSignedInLayer, Identity.requireAllowedLayer).pipe(Layer.provideMerge(Identity.layer(app.access.allowedEmails, options)));
            const noContent = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
            const serviceUnavailable = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
            const probe = (options.readiness ?? Effect.void).pipe(Effect.tapError(Effect.logWarning), Effect.match({ onFailure: () => serviceUnavailable, onSuccess: () => noContent }));
            const disabledPaths = new Set([
                WebApp.probes.liveness,
                WebApp.probes.readiness,
                ...Array.fromNullishOr(options.prometheus).map(({ path = '/metrics' }) => path),
                ...Array.fromNullishOr(options.otlpProxy).flatMap(({ signals = ['traces', 'logs', 'metrics'], prefix = '' }) => signals.map((signal) => HttpRouter.prefixPath(`/v1/${signal}`, prefix))),
            ]);
            const hosted = Layer.mergeAll(
                Identity.routes,
                HttpRouter.addAll([HttpRouter.route('GET', WebApp.probes.liveness, noContent), HttpRouter.route('GET', WebApp.probes.readiness, Ref.get(draining).pipe(Effect.flatMap((closing) => (closing ? Effect.succeed(serviceUnavailable) : probe))))]).pipe(Layer.provide(HttpRouter.disableLogger)),
                options.security === false ? Layer.empty : HttpRouter.middleware(Security.headers(options.security), { global: true }),
                ...Array.fromNullishOr(options.cors).map((cors) => HttpRouter.cors(cors)),
                ...Array.fromNullishOr(options.otlpProxy).map((proxy) => OtlpProxy.layerFromConfig(proxy)),
                ...Array.fromNullishOr(options.prometheus).map((metrics) => PrometheusMetrics.layerHttp(metrics)),
                Layer.effect(
                    HttpMiddleware.TracerDisabledWhen,
                    HttpMiddleware.TracerDisabledWhen.useSync((existing) => (request: HttpServerRequest.HttpServerRequest) => existing(request) || Option.exists(HttpServerRequest.toURL(request), ({ pathname }) => disabledPaths.has(pathname))),
                ),
            );
            return {
                app,
                options,
                draining: Ref.set(draining, true),
                served: Layer.unwrap(
                    Effect.gen(function* () {
                        const { runtime, services, router } = yield* bindings({ app, options });
                        const bound = yield* Effect.all(
                            Record.map(app.env, (binding, variable) =>
                                WebApp.Binding.$match(binding, {
                                    Sqlite: () => runtime.sqlite(variable),
                                    Bucket: () => runtime.bucket(variable),
                                    Postgres: () => runtime.postgres(variable),
                                    Kv: () => (runtime.kv === undefined ? HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`)() : runtime.kv(variable)),
                                    Secret: () => Config.Redacted(variable),
                                    Text: ({ value }) => Config.String(variable).pipe(Config.withDefault(value)),
                                    Json: ({ value }) => (runtime.json === undefined ? Config.schema(JsonString, variable).pipe(Config.withDefault(value)) : Effect.succeed(runtime.json(variable) ?? value)),
                                }),
                            ),
                            { concurrency: 'unbounded' },
                        ).pipe(
                            Effect.flatMap(
                                Schema.decodeUnknownEffect(
                                    Schema.Struct(
                                        Struct.map(
                                            app.env,
                                            Struct.lambda<Typed>((binding) => Bound[binding._tag]),
                                        ),
                                    ),
                                ),
                            ),
                        );
                        const provided = authServices.pipe(Layer.provideMerge(Layer.merge(services, webCrypto)));
                        return hosted.pipe(Layer.merge(routes(bound)), HttpRouter.provideRequest(provided), Layer.provide(provided), Layer.provide(router));
                    }),
                ),
            };
        },
    { BackgroundTasks },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
