import { env, exports } from 'cloudflare:workers';
import { type Array, Config, Effect, Function, Layer, Match, Option, Predicate, Record, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpMiddleware, HttpRouter } from 'effect/http';
import { App } from '#/app';
import { cloudflareTelemetry } from '#/cloudflare/telemetry';
import { Worker } from '#/cloudflare/worker';
import { WorkersKv } from '#/cloudflare/workers-kv';
import { HostingError } from '#/errors';
import { fetcherRendererLayer, rendererLayer } from '#/html/renderer';
import { Mount } from '#/mount';

// --- [MODELS] --------------------------------------------------------------------------

const RuntimeBinding = {
    sqlite: Schema.declare((value): value is D1Database => Predicate.hasProperty(value, 'prepare') && Predicate.isFunction(value.prepare), { expected: 'D1Database' }),
    bucket: Schema.declare((value): value is R2Bucket => Predicate.hasProperty(value, 'head') && Predicate.isFunction(value.head), { expected: 'R2Bucket' }),
    postgres: Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' }),
    kv: Schema.declare((value): value is KVNamespace => Predicate.hasProperty(value, 'getWithMetadata') && Predicate.isFunction(value.getWithMetadata), { expected: 'KVNamespace' }),
    assets: Schema.declare((value): value is Fetcher => Predicate.hasProperty(value, 'fetch') && Predicate.isFunction(value.fetch), { expected: 'Fetcher' }),
    images: Schema.declare((value): value is ImagesBinding => Predicate.hasProperty(value, 'input') && Predicate.isFunction(value.input), { expected: 'ImagesBinding' }),
    namespace: Schema.declare((value): value is DurableObjectNamespace => Predicate.hasProperty(value, 'getByName') && Predicate.isFunction(value.getByName), { expected: 'DurableObjectNamespace' }),
    rateLimit: Schema.declare((value): value is RateLimit => Predicate.hasProperty(value, 'limit') && Predicate.isFunction(value.limit), { expected: 'RateLimit' }),
} as const;
const decodeClusterObjects = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(Record.values(App.clusterObjects), RuntimeBinding.namespace)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = <S extends Schema.Decoder<unknown>>(schema: S, variable: string) => Schema.decodeUnknownEffect(schema)(Reflect.get(env, variable)).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `env.${variable}`)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Function.flow(
    Mount.make(({ app, options }) =>
        Effect.gen(function* () {
            const configured = yield* decode(Schema.NullishOr(Schema.NonEmptyString), App.workerAssets.variable);
            const assets = configured === null ? undefined : yield* decode(configured === undefined ? Schema.UndefinedOr(RuntimeBinding.assets) : RuntimeBinding.assets, configured ?? App.workerAssets.binding);
            return {
                runtime: {
                    sqlite: (variable: string) => Effect.all([decode(RuntimeBinding.sqlite, variable), Effect.promise(() => import('@rasm/database/dialects/sqlite/d1'))], { concurrency: 'unbounded' }).pipe(Effect.map(([db, { D1 }]) => D1.layer({ db }))),
                    bucket: (variable: string) =>
                        Effect.all(
                            [
                                Config.Literals(Struct.keys(App.environments), App.environmentVariable).pipe(Config.withDefault('production')),
                                decode(RuntimeBinding.bucket, variable),
                                Effect.promise(() => import('@rasm/object-storage/storage')).pipe(
                                    Effect.flatMap(({ ObjectStorage }) => ObjectStorage.awsEnvConfig),
                                    Effect.when(Config.NonEmptyString('AWS_ENDPOINT_URL_S3').pipe(Config.option, Config.map(Option.isSome))),
                                    Effect.map(Option.getOrUndefined),
                                ),
                                Effect.promise(() => import('@rasm/object-storage/providers/r2')),
                            ],
                            { concurrency: 'unbounded' },
                        ).pipe(Effect.map(([environment, bucket, signing, { R2 }]) => R2.layer({ bucket, name: app.resourceName(environment, variable), signing }))),
                    postgres: (variable: string) => Effect.map(decode(RuntimeBinding.postgres, variable), ({ connectionString }) => Redacted.make(connectionString)),
                    kv: (variable: string) => Effect.map(decode(RuntimeBinding.kv, variable), WorkersKv.layer),
                    read: (variable: string): unknown => Reflect.get(env, variable),
                    images: (variable: string) => decode(RuntimeBinding.images, variable),
                    cluster: (binding: Predicate.Refinement.Out<typeof App.clustered>) =>
                        decodeClusterObjects(exports).pipe(
                            Effect.mapBoth({ onFailure: HostingError.from({ _tag: 'Invalid' }, `exports.${binding._tag}`), onSuccess: (objects) => Record.map(App.clusterObjects, (exported) => objects[exported]) }),
                            Effect.flatMap((namespaces) =>
                                Match.valueTags(binding, {
                                    Queue: () => Effect.promise(() => import('@effect/platform-cloudflare/CloudflarePersistedQueue')).pipe(Effect.map((persisted) => persisted.layer(namespaces))),
                                    Workflow: () => Effect.promise(() => import('@effect/platform-cloudflare/CloudflareWorkflowEngine')).pipe(Effect.map((engine) => engine.layer(namespaces))),
                                    DurableObject: ({ entities }) => Effect.promise(() => import('@effect/platform-cloudflare/CloudflareCluster')).pipe(Effect.map((cluster) => cluster.layer({ ...namespaces, entities }))),
                                }),
                            ),
                        ),
                    rateLimit: (variable: string) =>
                        Effect.map(
                            decode(RuntimeBinding.rateLimit, variable),
                            (limiter) => (key: string) =>
                                Effect.tryPromise({ try: () => limiter.limit({ key }), catch: HostingError.from({ _tag: 'Unavailable' }, variable) }).pipe(
                                    Effect.filterOrFail(
                                        ({ success }) => success,
                                        () => HostingError.of({ _tag: 'Limited' }, variable),
                                    ),
                                    Effect.asVoid,
                                ),
                        ),
                },
                services: Layer.merge(assets === undefined ? rendererLayer({ ...options.renderer, readTemplate: (path) => Effect.fail(HostingError.of({ _tag: 'Unavailable' }, path)) }) : fetcherRendererLayer(assets, options.renderer), FetchHttpClient.layer),
                router: HttpRouter.middleware<{ provides: Mount }>()(
                    (effect) =>
                        Effect.provideServiceEffect(
                            effect,
                            Mount,
                            Effect.map(Worker, (execution) => ({
                                waitUntil: (task) => Effect.provideService(Worker.waitUntil(task), Worker, execution),
                                ...UndefinedOr.map(execution.cache, (cache) => ({
                                    purge: (tags: Array.NonEmptyReadonlyArray<string>) =>
                                        Effect.tryPromise({ try: () => cache.purge({ tags: [...tags] }), catch: HostingError.from({ _tag: 'Unavailable' }, 'cache.purge') }).pipe(
                                            Effect.filterOrFail(
                                                ({ success }) => success,
                                                ({ errors }) => HostingError.of({ _tag: 'Unavailable' }, 'cache.purge', errors),
                                            ),
                                        ),
                                })),
                            })),
                        ),
                    { global: true },
                ),
            };
        }),
    ),
    ({ app, options, served }) => Worker.make(cloudflareTelemetry({ resource: { serviceName: app.name } }), { ...options.worker, fetchMiddleware: HttpMiddleware.decompression(), fetch: served }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
