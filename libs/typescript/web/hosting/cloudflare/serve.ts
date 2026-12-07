import { Config, type Context, type Duration, Effect, Layer, Option, Predicate, type Record, Redacted, Schema, Struct } from 'effect';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient, HttpMiddleware, HttpRouter } from 'effect/http';
import { WebApp } from '#/app';
import { Worker } from '#/cloudflare/worker';
import { HostingError } from '#/error';
import type { Renderer } from '#/html/renderer';
import { mount } from '#/http/mount';

// --- [TYPES] ---------------------------------------------------------------------------

type MountRuntime = Parameters<typeof mount>[1];
type MountBound<E extends Record.ReadonlyRecord<string, WebApp['env'][string]>> = ReturnType<typeof mount.schema<E>>['Type'];
type MountServed<Extra = never> = Layer.Services<ReturnType<Parameters<typeof mount<Record.ReadonlyRecord<string, WebApp['env'][string]>>>[2]>> | Extra | HttpRouter.Request.From<'Requires', Extra>;
type BaseMountOptions = Omit<NonNullable<Parameters<typeof mount>[3]>, 'draining' | 'readiness'>;

interface ServeOptions<ReadinessErr = never> extends BaseMountOptions {
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly gracefulShutdownTimeout?: Duration.Input;
    readonly worker?: Pick<Parameters<typeof Worker>[1], 'disableLogger' | 'passThroughOnException' | 'flushTimeout'>;
}

interface ServeHtmlOptions<ReadinessErr = never> extends ServeOptions<ReadinessErr> {
    readonly renderer?: Parameters<typeof Renderer.fromFetcher>[1];
}

// --- [MODELS] --------------------------------------------------------------------------

const AssetBindingName = Schema.NullishOr(Schema.NonEmptyString);
const RuntimeBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    kv: Schema.declare((value): value is KVNamespace => Predicate.hasProperty(value, 'getWithMetadata') && Predicate.isFunction(value.getWithMetadata), { expected: 'KVNamespace' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildRuntime = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>>(app: WebApp<E>, readEnv: (variable: string) => unknown): MountRuntime => {
    const readBinding = <K extends keyof typeof RuntimeBinding>(kind: K, variable: string) => Schema.decodeUnknownEffect(RuntimeBinding[kind])(readEnv(variable));
    return {
        sqlite: Effect.fnUntraced(function* (variable: string) {
            const [db, { D1 }] = yield* Effect.all([readBinding('sqlite', variable), Effect.promise(() => import('@rasm/database/d1'))], { concurrency: 'unbounded' });
            return D1.layer({ db });
        }),
        bucket: Effect.fnUntraced(function* (variable: string) {
            const [environment, bucket, s3Endpoint, { R2 }, { ObjectStorage }] = yield* Effect.all(
                [
                    Config.Literals(Struct.keys(WebApp.environments), WebApp.environmentVariable).pipe(Config.withDefault('production')),
                    readBinding('bucket', variable),
                    Config.option(Config.NonEmptyString('AWS_ENDPOINT_URL_S3')),
                    Effect.promise(() => import('@rasm/object-storage/r2')),
                    Effect.promise(() => import('@rasm/object-storage/storage')),
                ],
                { concurrency: 'unbounded' },
            );
            const signing = Option.isSome(s3Endpoint) ? yield* ObjectStorage.awsEnvConfig : undefined;
            return R2.layer({ bucket, name: app.resourceName(environment, variable), ...(signing === undefined ? {} : { signing }) });
        }),
        postgres: (variable) => Effect.map(readBinding('postgres', variable), ({ connectionString }) => Redacted.make(connectionString)),
        kv: (variable) => Effect.map(readBinding('kv', variable), Worker.kv),
        json: readEnv,
    };
};

const loadRendererLayer = Effect.fnUntraced(function* (readEnv: (variable: string) => unknown, rendererOptions?: Parameters<typeof Renderer.fromFetcher>[1]) {
    const configuredAssetBinding = yield* Schema.decodeUnknownEffect(AssetBindingName)(readEnv(WebApp.workerAssets.variable)).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${WebApp.workerAssets.variable}`)));
    const assetBinding = configuredAssetBinding ?? WebApp.workerAssets.binding;
    const rawAssets = configuredAssetBinding === null ? undefined : readEnv(assetBinding);
    const assets = rawAssets === undefined && Predicate.isNullish(configuredAssetBinding) ? undefined : yield* Schema.decodeUnknownEffect(RuntimeBinding.assets)(rawAssets).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${assetBinding}`)));
    const { Renderer: HtmlRenderer } = yield* Effect.promise(() => import('#/html/renderer'));
    return assets === undefined
        ? HtmlRenderer.layer({
              ...rendererOptions,
              readTemplate: (path) => HostingError.of({ _tag: 'TemplateUnavailable' }, path)(),
          })
        : HtmlRenderer.fromFetcher(assets, rendererOptions);
});

const readEnvFrom =
    (env: Cloudflare.Env) =>
    (variable: string): unknown =>
        Object.hasOwn(env, variable) ? Reflect.get(env, variable) : undefined;

// --- [COMPOSITION] ---------------------------------------------------------------------

const webCryptoLayer = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));
const baseServices = Layer.mergeAll(webCryptoLayer, FetchHttpClient.layer);
const backgroundTasksMiddleware = HttpRouter.middleware<{ provides: Context.Service.Identifier<typeof mount.BackgroundTasks> }>()(
    (effect) =>
        Effect.provideServiceEffect(
            effect,
            mount.BackgroundTasks,
            Effect.map(Worker.Execution, (execution) => ({
                waitUntil: (task) => Effect.provideService(Worker.waitUntil(task), Worker.Execution, execution),
            })),
        ),
    { global: true },
);

const serveApp = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, RIn extends MountServed = MountServed, ReadinessErr = never>(app: WebApp<E>, routes: (bound: MountBound<E>) => Layer.Layer<A, Err, RIn>, options: ServeOptions<ReadinessErr> = {}) => {
    const { assetsRoot: _assetsRoot, trustedProxies: _trustedProxies, gracefulShutdownTimeout: _gracefulShutdownTimeout, worker: workerOptions, ...mountOptions } = options;
    const application = Worker.Env.pipe(
        Effect.map((env) => mount(app, buildRuntime(app, readEnvFrom(env)), routes, mountOptions).pipe(HttpRouter.provideRequest(baseServices), Layer.provide(baseServices), Layer.provide(backgroundTasksMiddleware))),
        Layer.unwrap,
    );
    return Worker(Worker.telemetry({ resource: { serviceName: app.name } }), {
        ...workerOptions,
        fetchMiddleware: HttpMiddleware.decompression(),
        fetch: application,
    });
};

const serveHtml = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, RIn extends MountServed<Renderer> = MountServed<Renderer>, ReadinessErr = never>(app: WebApp<E>, routes: (bound: MountBound<E>) => Layer.Layer<A, Err, RIn>, options: ServeHtmlOptions<ReadinessErr> = {}) => {
    const { assetsRoot: _assetsRoot, trustedProxies: _trustedProxies, gracefulShutdownTimeout: _gracefulShutdownTimeout, renderer: rendererOptions, worker: workerOptions, ...mountOptions } = options;
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const readEnv = readEnvFrom(yield* Worker.Env);
            const services = Layer.mergeAll(yield* loadRendererLayer(readEnv, rendererOptions), baseServices);
            return mount(app, buildRuntime(app, readEnv), routes, mountOptions).pipe(HttpRouter.provideRequest(services), Layer.provide(services), Layer.provide(backgroundTasksMiddleware));
        }),
    );
    return Worker(Worker.telemetry({ resource: { serviceName: app.name } }), {
        ...workerOptions,
        fetchMiddleware: HttpMiddleware.decompression(),
        fetch: application,
    });
};

const serve = Object.assign(serveApp, { html: serveHtml });

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
