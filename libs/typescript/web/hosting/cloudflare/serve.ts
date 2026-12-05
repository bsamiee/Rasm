import { Config, type Context, Effect, Layer, Option, Predicate, type Record, Redacted, Schema, Struct } from 'effect';
import { Aead, Cipher, Digest, Kdf, KeyAgreement, KeyWrap, Mac, SecureRandom, Signature } from 'effect/crypto';
import { FetchHttpClient, HttpRouter, HttpStatus } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { WebApp } from '#/app';
import { WorkerAssets } from '#/cloudflare/assets';
import { Worker } from '#/cloudflare/worker';
import { HostingError } from '#/error';
import { mount } from '#/http/mount';
import { Renderer } from '#/rendering/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

interface ServeOptions<ReadinessErr = never> extends Omit<NonNullable<Parameters<typeof mount<Record.ReadonlyRecord<string, WebApp['env'][string]>, never, never, Layer.Services<ReturnType<Parameters<typeof mount>[2]>>, ReadinessErr>>[3]>, 'draining'> {
    readonly renderer?: Parameters<typeof Renderer.fromFetcher>[1];
    readonly worker?: Pick<Parameters<typeof Worker>[1], 'disableLogger' | 'passThroughOnException' | 'flushTimeout'>;
}

// --- [MODELS] --------------------------------------------------------------------------

const AssetBindingName = Schema.NullishOr(Schema.NonEmptyString);
const WorkerBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    kv: Schema.declare((value): value is KVNamespace => Predicate.hasProperty(value, 'getWithMetadata') && Predicate.isFunction(value.getWithMetadata), { expected: 'KVNamespace' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const kvError = (method: string, key?: string) => (cause: unknown) =>
    new KeyValueStore.KeyValueStoreError({
        method,
        message: `KV ${method}${key === undefined ? '' : `(${key})`} failed`,
        ...(key === undefined ? {} : { key }),
        cause,
    });
const listKvKeys = (kv: KVNamespace): Effect.Effect<readonly string[], KeyValueStore.KeyValueStoreError> => {
    const collect = (cursor: string | undefined, acc: readonly string[]): Effect.Effect<readonly string[], KeyValueStore.KeyValueStoreError> =>
        Effect.tryPromise({
            try: () => kv.list(cursor === undefined ? undefined : { cursor }),
            catch: kvError('keys'),
        }).pipe(
            Effect.flatMap((page) => {
                const next = [...acc, ...page.keys.map(({ name }) => name)];
                return page.list_complete ? Effect.succeed(next) : collect(page.cursor, next);
            }),
        );
    return collect(undefined, []);
};
const kvStoreLayer = (kv: KVNamespace) =>
    Layer.succeed(
        KeyValueStore.KeyValueStore,
        KeyValueStore.make({
            get: (key) => Effect.tryPromise({ try: () => kv.get(key, 'text'), catch: kvError('get', key) }).pipe(Effect.map((value) => value ?? undefined)),
            getUint8Array: (key) => Effect.tryPromise({ try: () => kv.get(key, 'arrayBuffer'), catch: kvError('getUint8Array', key) }).pipe(Effect.map((value) => (value === null ? undefined : new Uint8Array(value)))),
            set: (key, value) => Effect.tryPromise({ try: () => kv.put(key, value), catch: kvError('set', key) }),
            remove: (key) => Effect.tryPromise({ try: () => kv.delete(key), catch: kvError('remove', key) }),
            keys: listKvKeys(kv),
            size: listKvKeys(kv).pipe(Effect.map((keys) => keys.length)),
            clear: listKvKeys(kv).pipe(Effect.flatMap((keys) => Effect.forEach(keys, (key) => Effect.tryPromise({ try: () => kv.delete(key), catch: kvError('clear', key) }), { concurrency: 10, discard: true }))),
        }),
    );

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
const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, ReadinessErr = never>(app: WebApp<E>, routes: Parameters<typeof mount<E, A, Err, Layer.Services<ReturnType<Parameters<typeof mount>[2]>>, ReadinessErr>>[2], options: ServeOptions<ReadinessErr> = {}) => {
    const { renderer: rendererOptions, worker: workerOptions, ...mountOptions } = options;
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const env = yield* Worker.Env;
            const readEnv = (variable: string): unknown => (Object.hasOwn(env, variable) ? Reflect.get(env, variable) : undefined);
            const readBinding = <K extends keyof typeof WorkerBinding>(kind: K, variable: string) => Schema.decodeUnknownEffect(WorkerBinding[kind])(readEnv(variable));
            const runtime: Parameters<typeof mount>[1] = {
                sqlite: Effect.fnUntraced(function* (variable) {
                    const [db, { D1 }] = yield* Effect.all([readBinding('sqlite', variable), Effect.promise(() => import('@rasm/database/d1'))]);
                    return D1.layer({ db });
                }),
                bucket: Effect.fnUntraced(function* (variable) {
                    const [environment, bucket, hasSigning, { R2 }, { ObjectStorage }] = yield* Effect.all([
                        Config.Literals(Struct.keys(WebApp.environments), WebApp.environmentVariable).pipe(Config.withDefault('production')),
                        readBinding('bucket', variable),
                        Config.option(Config.NonEmptyString('AWS_ENDPOINT_URL_S3')),
                        Effect.promise(() => import('@rasm/object-storage/r2')),
                        Effect.promise(() => import('@rasm/object-storage/storage')),
                    ]);
                    const signing = yield* Option.isSome(hasSigning) ? ObjectStorage.awsEnvConfig : Effect.undefined;
                    return R2.layer({ bucket, name: app.resourceName(environment, variable), ...(signing === undefined ? {} : { signing }) });
                }),
                postgres: (variable) => Effect.map(readBinding('postgres', variable), ({ connectionString }) => Redacted.make(connectionString)),
                kv: (variable) => Effect.map(readBinding('kv', variable), kvStoreLayer),
                json: readEnv,
            };
            const assetName = yield* Schema.decodeUnknownEffect(AssetBindingName)(readEnv(WorkerAssets.bindingVariable));
            const assetBinding = assetName ?? WorkerAssets.defaultBinding;
            const rawAssets = assetName === null ? undefined : readEnv(assetBinding);
            const assets = yield* rawAssets === undefined && Predicate.isNullish(assetName) ? Effect.undefined : Schema.decodeUnknownEffect(WorkerBinding.assets)(rawAssets).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, `env.${assetBinding}`)));
            const rendererLayer =
                assets === undefined
                    ? Renderer.layer({
                          ...rendererOptions,
                          readTemplate: (path) => HostingError.of({ _tag: 'TemplateUnavailable', status: HttpStatus.fromLiteral('ServiceUnavailable') }, path)(),
                      })
                    : Renderer.fromFetcher(assets, rendererOptions);
            const services = Layer.mergeAll(rendererLayer, webCryptoLayer, FetchHttpClient.layer);
            return mount(app, runtime, routes, mountOptions).pipe(HttpRouter.provideRequest(services), Layer.provide(services), Layer.provide(backgroundTasksMiddleware));
        }),
    );
    return Worker(Worker.telemetry({ resource: { serviceName: app.name } }), {
        ...workerOptions,
        fetch: application,
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
