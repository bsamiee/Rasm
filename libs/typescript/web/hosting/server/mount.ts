import type { Engine } from '@rasm/database/engine';
import type { ObjectStorage } from '@rasm/object-storage/storage';
import { Config, Context, Effect, Function, Layer, Record, Schema, type Scope, String, Struct } from 'effect';
import type { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { type HttpClient, HttpMiddleware, HttpRouter, type HttpServer, HttpServerResponse, HttpStatus } from 'effect/http';
import { OtlpProxy, PrometheusMetrics } from 'effect/observability';
import type { KeyValueStore } from 'effect/persistence';
import type { SqlClient, SqlError } from 'effect/sql';
import { WebApp } from '#/app';
import { HostingError } from '#/error';
import { Identity } from '#/identity';
import { Renderer } from '#/rendering/renderer';
import type { Security } from '#/security';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = WebApp['env'][string];
interface Typed extends Struct.Lambda {
    (binding: Binding): (typeof Bound)[Binding['_tag']];
    readonly '~lambda.in': Binding;
    readonly '~lambda.out': (typeof Bound)[this['~lambda.in']['_tag']];
}
interface Runtime {
    readonly sqlite: (variable: string) => Effect.Effect<(typeof Bound)['Sqlite']['Type'], Config.ConfigError | Schema.SchemaError>;
    readonly bucket: (variable: string) => Effect.Effect<(typeof Bound)['Bucket']['Type'], Config.ConfigError | Schema.SchemaError>;
    readonly postgres: (variable: string) => Effect.Effect<(typeof Bound)['Postgres']['Type'], Config.ConfigError | Schema.SchemaError>;
    readonly kv?: (variable: string) => Effect.Effect<(typeof Bound)['Kv']['Type'], Config.ConfigError | Schema.SchemaError>;
}
type CryptoServices = SecureRandom.SecureRandom | Digest.Digest | Mac.Mac | Signature.Signature | Aead.Aead | Cipher.Cipher | Kdf.Kdf | KeyAgreement.KeyAgreement | KeyWrap.KeyWrap;
type RequireSignedInService = Layer.Success<typeof Identity.requireSignedInLayer>;
type RequireAllowedService = Layer.Success<typeof Identity.requireAllowedLayer>;
type Served =
    | Renderer
    | Identity
    | RequireSignedInService
    | RequireAllowedService
    | HttpClient.HttpClient
    | CryptoServices
    | Layer.Success<typeof HttpServer.layerServices>
    | HttpRouter.HttpRouter
    | HttpRouter.Request<'Requires', Renderer>
    | HttpRouter.Request<'Requires', Identity>
    | HttpRouter.Request<'Requires', RequireSignedInService>
    | HttpRouter.Request<'Requires', RequireAllowedService>
    | HttpRouter.Request<'Requires', BackgroundTasks>
    | HttpRouter.Request<'Requires', HttpClient.HttpClient>
    | HttpRouter.Request<'Requires', CryptoServices>
    | HttpRouter.Request<'Error', unknown>
    | HttpRouter.Request<'GlobalError', unknown>;
interface MountOptions<ReadinessErr = never> {
    readonly renderer?: Parameters<typeof Renderer.layer>[0];
    readonly development?: boolean;
    readonly security?: Parameters<typeof Security.headers>[0] | false;
    readonly cors?: Parameters<typeof HttpRouter.cors>[0];
    readonly otlpProxy?: Parameters<typeof OtlpProxy.layerFromConfig>[0] | boolean;
    readonly prometheus?: Parameters<typeof PrometheusMetrics.layerHttp>[0] | boolean;
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
}

// --- [MODELS] --------------------------------------------------------------------------

const Bound = {
    Sqlite: Schema.declare((value): value is Layer.Layer<Engine | SqlClient.SqlClient, SqlError.SqlError | Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Postgres: Schema.Redacted(Schema.String),
    Bucket: Schema.declare((value): value is Layer.Layer<ObjectStorage, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Kv: Schema.declare((value): value is Layer.Layer<KeyValueStore.KeyValueStore, Config.ConfigError | Schema.SchemaError> => Layer.isLayer(value)),
    Secret: Schema.Redacted(Schema.String),
    Text: Schema.String,
    Json: Schema.Json,
} as const;

// --- [SERVICES] ------------------------------------------------------------------------

class BackgroundTasks extends Context.Service<BackgroundTasks, { readonly waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.Effect<void> }>()('@rasm/web-hosting/server/mount/BackgroundTasks') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBinding = (appName: string, runtime: Runtime, binding: Binding, variable: string) =>
    WebApp.Binding.$match(binding, {
        Sqlite: () => runtime.sqlite(variable),
        Bucket: () => runtime.bucket(variable),
        Postgres: () => runtime.postgres(variable),
        Kv: () => (runtime.kv === undefined ? HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: 'Kv' }, appName)() : runtime.kv(variable)),
        Secret: () => Config.Redacted(variable),
        Text: ({ value }) => Config.String(variable).pipe(Config.withDefault(value)),
        Json: ({ value }) => Config.schema(Schema.fromJsonString(Schema.Json), variable).pipe(Config.withDefault(value)),
    });
const probeRoutes = <ReadinessErr>(readiness?: Effect.Effect<void, ReadinessErr>, draining?: () => boolean) => {
    const livenessRoute = HttpRouter.add('GET', WebApp.probes.liveness, HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') })).pipe(Layer.provide(HttpRouter.disableLogger));
    const readinessHandler = Effect.gen(function* () {
        if (draining?.() === true) {
            return HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
        }
        if (readiness !== undefined) {
            const ok = yield* readiness.pipe(Effect.as(true), Effect.orElseSucceed(Function.constFalse));
            if (!ok) {
                return HttpServerResponse.empty({ status: HttpStatus.fromLiteral('ServiceUnavailable') });
            }
        }
        return HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NoContent') });
    });
    const readinessRoute = HttpRouter.add('GET', WebApp.probes.readiness, readinessHandler).pipe(Layer.provide(HttpRouter.disableLogger));
    return Layer.merge(livenessRoute, readinessRoute);
};
const tracerDisabledPaths = <ReadinessErr>(options: MountOptions<ReadinessErr>): ReadonlySet<string> => {
    const paths = new Set<string>([WebApp.probes.liveness, WebApp.probes.readiness]);
    if (options.prometheus !== undefined && options.prometheus !== false) {
        paths.add(options.prometheus === true ? '/metrics' : (options.prometheus.path ?? '/metrics'));
    }
    return paths;
};
const pathnameOf = (url: string): string => {
    const [pathname] = String.split(url, '?');
    return pathname;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const mountApp = <const E extends Record.ReadonlyRecord<string, Binding> = Record.ReadonlyRecord<string, Binding>, A = never, Err = never, RIn extends Served = never, ReadinessErr = never>(
    app: WebApp<E>,
    runtime: Runtime,
    routes: (bound: Schema.Struct<{ readonly [K in keyof E]: Struct.Apply<Typed, E[K]> }>['Type']) => Layer.Layer<A, Err, RIn>,
    options: MountOptions<ReadinessErr> & { readonly draining?: () => boolean } = {},
) => {
    const identityLayer = Identity.layer(app.access.allowedEmails, options.development === undefined ? {} : { development: options.development });
    const middlewareLayers = Layer.mergeAll(Identity.requireSignedInLayer, Identity.requireAllowedLayer).pipe(Layer.provide(identityLayer));
    const rendererLayer = options.renderer === undefined ? Layer.empty : Renderer.layer(options.renderer);
    const services = Layer.mergeAll(rendererLayer, identityLayer, middlewareLayers);
    const optionalRoutes = Layer.mergeAll(
        probeRoutes(options.readiness, options.draining),
        options.cors === undefined ? Layer.empty : HttpRouter.cors(options.cors),
        options.otlpProxy === undefined || options.otlpProxy === false ? Layer.empty : OtlpProxy.layerFromConfig(options.otlpProxy === true ? {} : options.otlpProxy),
        options.prometheus === undefined || options.prometheus === false ? Layer.empty : PrometheusMetrics.layerHttp(options.prometheus === true ? {} : options.prometheus),
    );
    const disabledPaths = tracerDisabledPaths(options);
    const tracerFilter = Layer.succeed(HttpMiddleware.TracerDisabledWhen, (request) => {
        const pathname = pathnameOf(request.url);
        if (disabledPaths.has(pathname)) {
            return true;
        }
        if (options.otlpProxy !== undefined && options.otlpProxy !== false) {
            const prefix = options.otlpProxy === true ? '' : (options.otlpProxy.prefix ?? '');
            if (pathname === `${prefix}/v1/traces` || pathname === `${prefix}/v1/logs` || pathname === `${prefix}/v1/metrics`) {
                return true;
            }
        }
        return false;
    });
    const resolved = Record.map(app.env, (binding, variable) => resolveBinding(app.name, runtime, binding, variable));
    const typed: Schema.Decoder<Schema.Struct<{ readonly [K in keyof E]: Struct.Apply<Typed, E[K]> }>['Type']> = Schema.Struct(
        Struct.map(
            app.env,
            Struct.lambda<Typed>((binding) => Bound[binding._tag]),
        ),
    );
    return Effect.all(resolved, { concurrency: 'unbounded' }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(typed)),
        Effect.map((bound) => {
            const appRoutes = routes(bound);
            const merged = Layer.mergeAll(appRoutes, Identity.routes, optionalRoutes);
            return merged.pipe(HttpRouter.provideRequest(services), Layer.provide(services), Layer.provide(tracerFilter));
        }),
        Layer.unwrap,
    );
};

const mount = Object.assign(mountApp, {
    BackgroundTasks,
    waitUntil: <A, E>(effect: Effect.Effect<A, E, Scope.Scope>) => Effect.flatMap(BackgroundTasks, ({ waitUntil }) => waitUntil(effect)),
    pathnameOf,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { mount };
