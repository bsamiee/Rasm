import type { Engine } from '@rasm/database/engine';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { Config, Context, Effect, Layer, Option, Record, Schema, type Scope, Struct } from 'effect';
import type { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { type HttpClient, HttpMiddleware, HttpRouter, type HttpServer, HttpServerRequest, HttpServerResponse, HttpStatus } from 'effect/http';
import { OtlpProxy, PrometheusMetrics } from 'effect/observability';
import type { KeyValueStore } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import { WebApp } from '#/app';
import { Identity } from '#/auth/identity';
import { HostingError } from '#/error';
import { Security } from '#/http/security';
import type { Renderer } from '#/react/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = WebApp['env'][string];
interface Typed extends Struct.Lambda {
    (binding: Binding): (typeof Bound)[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': (typeof Bound)[this['~lambda.in']['_tag']];
}
type Runtime = {
    readonly [K in 'Sqlite' | 'Bucket' | 'Postgres' as Lowercase<K>]: (variable: string) => Effect.Effect<(typeof Bound)[K]['Type'], Config.ConfigError | Schema.SchemaError>;
} & {
    readonly kv?: (variable: string) => Effect.Effect<(typeof Bound)['Kv']['Type'], Config.ConfigError | Schema.SchemaError>;
    readonly json?: (variable: string) => unknown;
};
type SharedServices = Renderer | Identity | Layer.Success<typeof Identity.requireSignedInLayer | typeof Identity.requireAllowedLayer> | HttpClient.HttpClient | SecureRandom.SecureRandom | Digest.Digest | Mac.Mac | Signature.Signature | Aead.Aead | Cipher.Cipher | Kdf.Kdf | KeyAgreement.KeyAgreement | KeyWrap.KeyWrap;
type Served = SharedServices | Layer.Success<typeof HttpServer.layerServices> | HttpRouter.HttpRouter | HttpRouter.Request.From<'Requires', SharedServices | BackgroundTasks> | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown>;

// --- [MODELS] --------------------------------------------------------------------------

const JsonFromString = Schema.fromJsonString(Schema.Json);
const Bound = {
    Sqlite: Schema.declare((value): value is Layer.Layer<Engine | SqlClient.SqlClient, SqlError.SqlError | Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Postgres: Schema.Redacted(Schema.String),
    Bucket: Schema.declare((value): value is Layer.Layer<ObjectStorage, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Kv: Schema.declare((value): value is Layer.Layer<KeyValueStore.KeyValueStore, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Secret: Schema.Redacted(Schema.String),
    Text: Schema.String,
    Json: Schema.Json,
} as const satisfies Record<Binding['_tag'], Schema.Top>;

// --- [SERVICES] ------------------------------------------------------------------------

class BackgroundTasks extends Context.Service<BackgroundTasks, { readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void> }>()('@rasm/web-hosting/http/mount/BackgroundTasks') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundSchema = <const E extends Record.ReadonlyRecord<string, Binding>>(env: E) =>
    Schema.Struct(
        Struct.map(
            env,
            Struct.lambda<Typed>((binding) => Bound[binding._tag]),
        ),
    );
const resolveFlagOption = <T extends object>(option: T | boolean | undefined, defaults: T): T | undefined => {
    if (option === true) {
        return defaults;
    }
    return option === false ? undefined : option;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const mountApp = <const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, A = never, Err = never, RIn extends Served = Served, ReadinessErr = never>(
    app: WebApp<E>,
    runtime: Runtime,
    routes: (bound: ReturnType<typeof boundSchema<E>>['Type']) => Layer.Layer<A, Err, RIn>,
    options: {
        readonly development?: boolean;
        readonly security?: Parameters<typeof Security.headers>[0] | false;
        readonly cors?: Parameters<typeof HttpRouter.cors>[0];
        readonly otlpProxy?: Parameters<typeof OtlpProxy.layerFromConfig>[0] | boolean;
        readonly prometheus?: Parameters<typeof PrometheusMetrics.layerHttp>[0] | boolean;
        readonly readiness?: Effect.Effect<void, ReadinessErr>;
        readonly draining?: () => boolean;
    } = {},
) => {
    const authServices = Layer.mergeAll(Identity.requireSignedInLayer, Identity.requireAllowedLayer).pipe(Layer.provideMerge(Identity.layer(app.access.allowedEmails, options)));
    const otlpProxy = resolveFlagOption(options.otlpProxy, {});
    const prometheus = resolveFlagOption(options.prometheus, {});
    const noContent = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
    const serviceUnavailable = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
    const checkReadiness = options.readiness === undefined ? Effect.succeed(noContent) : options.readiness.pipe(Effect.tapError(Effect.logWarning), Effect.match({ onFailure: () => serviceUnavailable, onSuccess: () => noContent }));
    const readinessHandler = options.draining === undefined ? checkReadiness : Effect.suspend(() => (options.draining?.() === true ? Effect.succeed(serviceUnavailable) : checkReadiness));
    const optionalRoutes = Layer.mergeAll(
        HttpRouter.addAll([HttpRouter.route('GET', WebApp.probes.liveness, noContent), HttpRouter.route('GET', WebApp.probes.readiness, readinessHandler)]).pipe(Layer.provide(HttpRouter.disableLogger)),
        options.security === false ? Layer.empty : HttpRouter.middleware(Security.headers(options.security), { global: true }),
        options.cors === undefined ? Layer.empty : HttpRouter.cors(options.cors),
        otlpProxy === undefined ? Layer.empty : OtlpProxy.layerFromConfig(otlpProxy),
        prometheus === undefined ? Layer.empty : PrometheusMetrics.layerHttp(prometheus),
    );
    const disabledPaths = new Set([
        WebApp.probes.liveness,
        WebApp.probes.readiness,
        ...(prometheus === undefined ? [] : [prometheus.path ?? '/metrics']),
        ...(otlpProxy === undefined ? [] : (otlpProxy.signals ?? ['traces', 'logs', 'metrics']).map((signal) => HttpRouter.prefixPath(`/v1/${signal}`, otlpProxy.prefix ?? ''))),
    ]);
    const tracerFilter = Layer.effect(
        HttpMiddleware.TracerDisabledWhen,
        Effect.map(HttpMiddleware.TracerDisabledWhen, (existing) => (request: HttpServerRequest.HttpServerRequest) => existing(request) || Option.exists(HttpServerRequest.toURL(request), ({ pathname }) => disabledPaths.has(pathname))),
    );
    const resolved = Record.map(app.env, (binding, variable) =>
        WebApp.Binding.$match(binding, {
            Sqlite: () => runtime.sqlite(variable),
            Bucket: () => runtime.bucket(variable),
            Postgres: () => runtime.postgres(variable),
            Kv: () => (runtime.kv === undefined ? HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: binding._tag }, app.name)() : runtime.kv(variable)),
            Secret: () => Config.Redacted(variable),
            Text: ({ value }) => Config.String(variable).pipe(Config.withDefault(value)),
            Json: ({ value }) => {
                const readJson = runtime.json;
                if (readJson === undefined) {
                    return Config.schema(JsonFromString, variable).pipe(Config.withDefault(value));
                }
                return Effect.sync(() => {
                    const bound = readJson(variable);
                    return bound === undefined ? value : bound;
                });
            },
        }),
    );
    const typed = boundSchema(app.env);
    return Effect.all(resolved, { concurrency: 'unbounded' }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(typed)),
        Effect.map((bound) => Layer.mergeAll(Identity.routes, optionalRoutes, tracerFilter).pipe(Layer.merge(routes(bound)), HttpRouter.provideRequest(authServices), Layer.provide(authServices))),
        Layer.unwrap,
    );
};

const mount = Object.assign(mountApp, {
    BackgroundTasks,
    waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => BackgroundTasks.use(({ waitUntil }) => waitUntil(effect)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
