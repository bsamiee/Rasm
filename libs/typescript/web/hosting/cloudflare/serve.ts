import { Config, type Context, type Duration, Effect, Layer, Option, Predicate, type Record, Redacted, Schema, Struct } from 'effect';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient, HttpMiddleware, HttpRouter } from 'effect/http';
import { WebApp } from '#/app';
import { Worker } from '#/cloudflare/worker';
import { HostingError } from '#/error';
import { mount } from '#/http/mount';
import { Renderer } from '#/react/renderer';

// --- [MODELS] --------------------------------------------------------------------------

const AssetBindingName = Schema.NullishOr(Schema.NonEmptyString);
const RuntimeBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    kv: Schema.declare((value): value is KVNamespace => Predicate.hasProperty(value, 'getWithMetadata') && Predicate.isFunction(value.getWithMetadata), { expected: 'KVNamespace' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const webCryptoLayer = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));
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
const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, ReadinessErr = never>(
    app: WebApp<E>,
    routes: Parameters<typeof mount<E, A, Err>>[2],
    options: Omit<NonNullable<Parameters<typeof mount>[3]>, 'draining' | 'readiness'> & {
        readonly readiness?: Effect.Effect<void, ReadinessErr>;
        readonly assetsRoot?: string;
        readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
        readonly gracefulShutdownTimeout?: Duration.Input;
        readonly renderer?: Parameters<typeof Renderer.fromFetcher>[1];
        readonly worker?: Pick<Parameters<typeof Worker>[1], 'disableLogger' | 'passThroughOnException' | 'flushTimeout'>;
    } = {},
) => {
    const { assetsRoot: _assetsRoot, trustedProxies: _trustedProxies, gracefulShutdownTimeout: _gracefulShutdownTimeout, renderer: rendererOptions, worker: workerOptions, ...mountOptions } = options;
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const env = yield* Worker.Env;
            const readEnv = (variable: string): unknown => (Object.hasOwn(env, variable) ? Reflect.get(env, variable) : undefined);
            const readBinding = <K extends keyof typeof RuntimeBinding>(kind: K, variable: string) => Schema.decodeUnknownEffect(RuntimeBinding[kind])(readEnv(variable));
            const runtime: Parameters<typeof mount>[1] = {
                sqlite: Effect.fnUntraced(function* (variable) {
                    const [db, { D1 }] = yield* Effect.all([readBinding('sqlite', variable), Effect.promise(() => import('@rasm/database/d1'))], { concurrency: 'unbounded' });
                    return D1.layer({ db });
                }),
                bucket: Effect.fnUntraced(function* (variable) {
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
            const configuredAssetBinding = yield* Schema.decodeUnknownEffect(AssetBindingName)(readEnv(WebApp.workerAssets.variable)).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${WebApp.workerAssets.variable}`)));
            const assetBinding = configuredAssetBinding ?? WebApp.workerAssets.binding;
            const rawAssets = configuredAssetBinding === null ? undefined : readEnv(assetBinding);
            const assets = rawAssets === undefined && Predicate.isNullish(configuredAssetBinding) ? undefined : yield* Schema.decodeUnknownEffect(RuntimeBinding.assets)(rawAssets).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${assetBinding}`)));
            const rendererLayer =
                assets === undefined
                    ? Renderer.layer({
                          ...rendererOptions,
                          readTemplate: (path) => HostingError.of({ _tag: 'TemplateUnavailable' }, path)(),
                      })
                    : Renderer.fromFetcher(assets, rendererOptions);
            const services = Layer.mergeAll(rendererLayer, webCryptoLayer, FetchHttpClient.layer);
            return mount(app, runtime, routes, mountOptions).pipe(HttpRouter.provideRequest(services), Layer.provide(services), Layer.provide(backgroundTasksMiddleware));
        }),
    );
    return Worker(Worker.telemetry({ resource: { serviceName: app.name } }), {
        ...workerOptions,
        fetchMiddleware: HttpMiddleware.decompression(),
        fetch: application,
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
