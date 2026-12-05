import { env as ambientEnv } from 'cloudflare:workers';
import { Config, type Context, type Duration, Effect, Layer, Option, Predicate, type Record, Redacted, Schema, Struct } from 'effect';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient, HttpRouter, HttpServer } from 'effect/http';
import { WebApp } from '#/app';
import { HostingError } from '#/error';
import { Renderer } from '#/rendering/renderer';
import { Security } from '#/security';
import { mount } from '#/server/mount';
import { Worker } from '#/worker';

// --- [TYPES] ---------------------------------------------------------------------------

type Served = Layer.Services<ReturnType<Parameters<typeof mount>[2]>>;
interface ServeOptions extends Omit<NonNullable<Parameters<typeof mount>[3]>, 'renderer' | 'draining'> {
    readonly renderer?: Omit<NonNullable<NonNullable<Parameters<typeof mount>[3]>['renderer']>, 'readTemplate'>;
    readonly worker?: {
        readonly disableLogger?: boolean;
        readonly passThroughOnException?: boolean;
        readonly flushTimeout?: Duration.Input;
    };
}

// --- [MODELS] --------------------------------------------------------------------------

const WorkerBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const readBinding = <K extends keyof typeof WorkerBinding>(kind: K, variable: string) =>
    Effect.serviceOption(Worker.Env).pipe(
        Effect.map(Option.getOrElse(() => ambientEnv)),
        Effect.flatMap((source) => Schema.decodeUnknownEffect(WorkerBinding[kind])(Reflect.get(source, variable))),
    );
const webCryptoLayer = Layer.mergeAll(Digest.layerWebCrypto, Mac.layerWebCrypto, Signature.layerWebCrypto, Aead.layerWebCrypto, Cipher.layerWebCrypto, Kdf.layerWebCrypto, KeyAgreement.layerWebCrypto, KeyWrap.layerWebCrypto).pipe(Layer.provideMerge(SecureRandom.layerWebCrypto));
const backgroundTasksMiddleware = HttpRouter.middleware<{ provides: Context.Service.Identifier<typeof mount.BackgroundTasks> }>()(
    (effect) =>
        Effect.provideServiceEffect(
            effect,
            mount.BackgroundTasks,
            Effect.map(Effect.context<Context.Service.Identifier<typeof Worker.Execution>>(), (invocation) => ({
                waitUntil: (task) => Worker.waitUntil(task).pipe(Effect.provideContext(invocation)),
            })),
        ),
    { global: true },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never>(app: WebApp<E>, routes: (bound: ReturnType<typeof mount.schema<E>>['Type']) => Layer.Layer<A, Err, Served>, options: ServeOptions = {}) => {
    const { renderer: rendererOptions, worker: workerOptions, ...mountOptions } = options;
    const runtime: Parameters<typeof mount>[1] = {
        sqlite: Effect.fnUntraced(function* (variable: string) {
            const [db, { D1 }] = yield* Effect.all([readBinding('sqlite', variable), Effect.promise(() => import('@rasm/database/d1'))]);
            return D1.layer({ db });
        }),
        bucket: Effect.fnUntraced(function* (variable: string) {
            const [environment, bucket, { R2 }, { ObjectStorage }] = yield* Effect.all([
                Config.Literals(Struct.keys(WebApp.environments), WebApp.environmentVariable).pipe(Config.withDefault('production')),
                readBinding('bucket', variable),
                Effect.promise(() => import('@rasm/object-storage/r2')),
                Effect.promise(() => import('@rasm/object-storage/storage')),
            ]);
            return R2.layerConfig({ bucket: Config.succeed(bucket), name: Config.succeed(app.resourceName(environment, variable)), signing: ObjectStorage.awsEnvConfig });
        }),
        postgres: (variable) => Effect.map(readBinding('postgres', variable), ({ connectionString }) => Redacted.make(connectionString)),
    };
    const requestServices = Layer.merge(webCryptoLayer, FetchHttpClient.layer);
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const assets = yield* readBinding('assets', 'ASSETS').pipe(Effect.option);
            const rendererLayer = Option.match(assets, {
                onNone: () => Renderer.layer({ ...rendererOptions, readTemplate: (path) => HostingError.of({ _tag: 'TemplateUnavailable', status: 503 }, `Template ${path}`)() }),
                onSome: (fetcher) => Renderer.fromFetcher(fetcher, rendererOptions),
            });
            const mounted = mount(app, runtime, routes, mountOptions);
            return mounted.pipe(HttpRouter.provideRequest(rendererLayer), Layer.provide(rendererLayer), Layer.provide(backgroundTasksMiddleware));
        }),
    ).pipe(HttpRouter.provideRequest(requestServices), Layer.provide(requestServices), Layer.provide(HttpServer.layerServices));
    const telemetryLayer = Worker.telemetry({ resource: { serviceName: app.name } });
    return Worker(telemetryLayer, {
        ...workerOptions,
        fetch: application,
        ...(mountOptions.security === false ? {} : { fetchMiddleware: Security.headers(mountOptions.security) }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
