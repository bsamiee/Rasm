import { layer } from '@effect/platform-cloudflare/CloudflareTracer';
import { env, exports } from 'cloudflare:workers';
import { type Array, Config, Effect, Function, Layer, Option, Predicate, Record, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse, HttpMiddleware, HttpRouter } from 'effect/http';
import { App } from '#/app';
import { CloudflareWorker } from '#/cloudflare/worker';
import { WorkersKv } from '#/cloudflare/workers-kv';
import { HostingError } from '#/errors';
import { WebHost } from '#/host';
import { HtmlRenderer } from '#/html/renderer';

// --- [OPERATIONS] ----------------------------------------------------------------------

const holding = <T>(member: keyof T & string, expected: string) => Schema.declare((value): value is T => Predicate.hasProperty(value, member) && Predicate.isFunction(value[member]), { expected });

const Assets = holding<Fetcher>('fetch', 'Fetcher');
const Database = holding<D1Database>('prepare', 'D1Database');
const Bucket = holding<R2Bucket>('head', 'R2Bucket');
const Kv = holding<KVNamespace>('getWithMetadata', 'KVNamespace');
const Images = holding<ImagesBinding>('input', 'ImagesBinding');
const Limiter = holding<RateLimit>('limit', 'RateLimit');
const Postgres = Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' });

const decodeClusterObjects = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(Record.values(App.clusterObjects), holding<DurableObjectNamespace>('getByName', 'DurableObjectNamespace'))));

const decode = <S extends Schema.Decoder<unknown>>(schema: S, variable: string) => Schema.decodeUnknownEffect(schema)(Reflect.get(env, variable)).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `env.${variable}`)));

const cluster = decodeClusterObjects(exports).pipe(
    Effect.mapError(HostingError.from({ _tag: 'Invalid' }, 'exports')),
    Effect.zipWith(
        Effect.promise(() => import('#/cloudflare/cluster-layers')),
        (objects, { clusterLayers }) => clusterLayers(Record.map(App.clusterObjects, (exported) => objects[exported])),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const serveApp = Function.flow(
    WebHost.make(({ app, options }) =>
        Effect.gen(function* () {
            const configured = yield* decode(Schema.NullishOr(Schema.NonEmptyString), App.variables.assetsBinding);
            const assets = configured === null ? undefined : yield* decode(configured === undefined ? Schema.UndefinedOr(Assets) : Assets, configured ?? App.workerAssets.binding);
            return {
                bindings: (variable: string) => ({
                    Sqlite: () => Effect.all([decode(Database, variable), Effect.promise(() => import('@rasm/database/dialects/sqlite/d1'))]).pipe(Effect.map(([db, { D1 }]) => D1.layer({ db }))),
                    Bucket: () =>
                        Effect.all([
                            Config.Literals(Struct.keys(App.environments), App.variables.environment).pipe(Config.withDefault('production')),
                            decode(Bucket, variable),
                            Effect.promise(() => import('@rasm/object-storage/storage')).pipe(
                                Effect.flatMap(({ ObjectStorage }) => ObjectStorage.awsEnvConfig),
                                Effect.when(Config.NonEmptyString('AWS_ENDPOINT_URL_S3').pipe(Config.option, Config.map(Option.isSome))),
                                Effect.map(Option.getOrUndefined),
                            ),
                            Effect.promise(() => import('@rasm/object-storage/providers/r2')),
                        ]).pipe(Effect.map(([environment, bucket, signing, { R2 }]) => R2.layer({ bucket, name: app.resourceName(environment, variable), signing }))),
                    Postgres: () => Effect.map(decode(Postgres, variable), ({ connectionString }) => Redacted.make(connectionString)),
                    Kv: () => Effect.map(decode(Kv, variable), WorkersKv.layer),
                    Json: ({ value }: Parameters<typeof App.Binding.Json>[0]) => Effect.map(decode(Schema.UndefinedOr(Schema.Json), variable), (held) => held ?? value),
                    Images: () => decode(Images, variable),
                    Queue: () => Effect.flatMap(cluster, ({ Queue }) => Queue()),
                    Workflow: () => Effect.flatMap(cluster, ({ Workflow }) => Workflow()),
                    DurableObject: (binding: Parameters<typeof App.Binding.DurableObject>[0]) => Effect.flatMap(cluster, ({ DurableObject }) => DurableObject(binding)),
                    RateLimit: () =>
                        Effect.map(
                            decode(Limiter, variable),
                            (limiter) => (key: string) =>
                                Effect.tryPromise({ try: () => limiter.limit({ key }), catch: HostingError.from({ _tag: 'Unavailable' }, variable) }).pipe(
                                    Effect.filterOrFail(
                                        ({ success }) => success,
                                        () => HostingError.of({ _tag: 'RateLimited' }, variable),
                                    ),
                                    Effect.asVoid,
                                ),
                        ),
                }),
                services: HtmlRenderer.make(
                    (path: string) =>
                        HttpClient.HttpClient.use((client) => HttpClient.withScope(client).get(new URL(path, 'https://assets.invalid'))).pipe(
                            Effect.flatMap(HttpClientResponse.filterStatusOk),
                            Effect.flatMap(({ text }) => text),
                            Effect.scoped,
                            Effect.provide(
                                Layer.provide(
                                    FetchHttpClient.layer,
                                    Layer.succeed(FetchHttpClient.Fetch, (input, init) => (assets === undefined ? Promise.reject(new TypeError(`${app.name} binds no static assets`)) : assets.fetch(new Request(input, init)))),
                                ),
                            ),
                            Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, path)),
                        ),
                    options.renderer,
                ).pipe(Layer.effect(HtmlRenderer), Layer.merge(FetchHttpClient.layer)),
                router: HttpRouter.middleware<{ provides: WebHost }>()(
                    (effect) =>
                        Effect.provideServiceEffect(
                            effect,
                            WebHost,
                            Effect.map(CloudflareWorker, (execution) => ({
                                waitUntil: (task) => Effect.provideService(CloudflareWorker.waitUntil(task), CloudflareWorker, execution),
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
    ({ app, options, appLayer, state }) =>
        CloudflareWorker.make(Layer.unwrap(Effect.promise(() => import('@rasm/telemetry/otlp')).pipe(Effect.map(({ OtlpTelemetry }) => OtlpTelemetry.layer({ resource: { serviceName: app.name } })))).pipe(Layer.provideMerge([layer, FetchHttpClient.layer]), Layer.merge(state)), {
            ...options.worker,
            fetchMiddleware: HttpMiddleware.decompression(),
            fetch: appLayer,
            ...(!Record.isEmptyRecord(app.schedules) && { scheduled: ({ cron }: ScheduledController) => WebHost.trigger(Record.keys(Record.filter(app.schedules, (expression) => expression === cron))) }),
        }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveApp };
