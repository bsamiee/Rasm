import { layer } from '@effect/platform-cloudflare/CloudflareTracer';
import { env, exports } from 'cloudflare:workers';
import { Config, Duration, Effect, Function, Layer, Option, Predicate, Record, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse, HttpMiddleware, HttpRouter } from 'effect/http';
import { App } from '#/app';
import { CloudflareWorker } from '#/cloudflare/worker';
import { WorkersKv } from '#/cloudflare/workers-kv';
import { HostingError } from '#/errors';
import { WebHost } from '#/host';
import { HtmlRenderer } from '#/html/renderer';
import { ReservedNames } from '#/reserved-names';

// --- [TYPES] ---------------------------------------------------------------------------

const Postgres = Schema.declare((value): value is Hyperdrive => Predicate.hasProperty(value, 'connectionString') && Predicate.isString(value.connectionString), { expected: 'Hyperdrive' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const declareBinding = <T>(member: keyof T & string, expected: string) => Schema.declare((value): value is T => Predicate.hasProperty(value, member) && Predicate.isFunction(value[member]), { expected });

const Assets = declareBinding<Fetcher>('fetch', 'Fetcher');

const decodeClusterObjects = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(Record.values(ReservedNames.clusterObjects), declareBinding<DurableObjectNamespace>('getByName', 'DurableObjectNamespace'))));

const read = <S extends Schema.Decoder<unknown>>(schema: S) => {
    const decode = Schema.decodeUnknownEffect(schema);
    return ({ variable }: { readonly variable: string }) => decode(Reflect.get(env, variable)).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `env.${variable}`)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const openCluster = Effect.suspend(() => decodeClusterObjects(exports)).pipe(
    Effect.mapError(HostingError.from({ _tag: 'Invalid' }, 'exports')),
    Effect.zipWith(
        Effect.promise(() => import('#/cloudflare/cluster-bindings')),
        (objects, { clusterBindings }) => clusterBindings(Record.map(ReservedNames.clusterObjects, (className) => objects[className])),
    ),
);

const serveApp = Function.flow(
    WebHost.runtime(({ app, options }) =>
        Effect.gen(function* () {
            const assetsBinding = yield* read(Schema.NullishOr(Schema.NonEmptyString))({ variable: ReservedNames.variables.assetsBinding });
            const assets = assetsBinding === null ? undefined : yield* read(assetsBinding === undefined ? Schema.UndefinedOr(Assets) : Assets)({ variable: assetsBinding ?? ReservedNames.workerAssets.binding });
            const cluster = yield* Effect.cached(openCluster);
            const readBucket = read(declareBinding<R2Bucket>('head', 'R2Bucket'));
            const readLimiter = read(declareBinding<RateLimit>('limit', 'RateLimit'));
            const json = read(Schema.UndefinedOr(Schema.Json));
            return {
                bindings: {
                    Sqlite: Function.flow(
                        read(declareBinding<D1Database>('prepare', 'D1Database')),
                        Effect.zipWith(
                            Effect.promise(() => import('@rasm/database/dialects/sqlite/d1.workerd')),
                            (db, { D1 }) => D1.layer({ db }),
                        ),
                    ),
                    Bucket: ({ variable }: { readonly variable: string }) =>
                        Effect.all([
                            Config.Literals(Struct.keys(App.environments), ReservedNames.variables.environment).pipe(Config.withDefault('production')),
                            readBucket({ variable }),
                            Effect.promise(() => import('@rasm/object-storage/signature-v4')),
                            Effect.promise(() => import('@rasm/object-storage/providers/r2.workerd')),
                        ]).pipe(
                            Effect.flatMap(([environment, bucket, { SignatureV4 }, { R2 }]) =>
                                Config.all({ bucket: Config.succeed(app.resourceName(environment, variable)), ...SignatureV4.environment }).pipe(
                                    Effect.map((settings) => new SignatureV4(settings)),
                                    Effect.when(SignatureV4.environment.endpoint.pipe(Config.option, Config.map(Option.isSome))),
                                    Effect.map((signature) => R2.layer({ bucket, signature: Option.getOrUndefined(signature) })),
                                ),
                            ),
                        ),
                    Postgres: Function.flow(
                        read(Postgres),
                        Effect.map(({ connectionString }) => Redacted.make(connectionString)),
                    ),
                    Kv: Function.flow(read(declareBinding<KVNamespace>('getWithMetadata', 'KVNamespace')), Effect.map(WorkersKv.layer)),
                    Json: ({ variable, value }: Parameters<typeof App.Binding.Json>[0] & { readonly variable: string }) => Effect.map(json({ variable }), (configured) => configured ?? value),
                    Images: read(declareBinding<ImagesBinding>('input', 'ImagesBinding')),
                    Queue: () => Effect.flatMap(cluster, ({ Queue }) => Queue()),
                    Workflow: () => Effect.flatMap(cluster, ({ Workflow }) => Workflow()),
                    DurableObject: (binding: Parameters<typeof App.Binding.DurableObject>[0]) => Effect.flatMap(cluster, ({ DurableObject }) => DurableObject(binding)),
                    RateLimit: ({ variable, period }: Parameters<typeof App.Binding.RateLimit>[0] & { readonly variable: string }) =>
                        Effect.map(
                            readLimiter({ variable }),
                            (limiter) => (key: string) =>
                                Effect.tryPromise({ try: () => limiter.limit({ key }), catch: HostingError.from({ _tag: 'Unavailable' }, variable) }).pipe(
                                    Effect.filterOrFail(
                                        ({ success }) => success,
                                        () => HostingError.of({ _tag: 'RateLimited', retryAfter: Duration.seconds(period) }, variable),
                                    ),
                                    Effect.asVoid,
                                ),
                        ),
                },
                services: HtmlRenderer.layer(
                    (path: string) =>
                        HttpClient.HttpClient.use((client) => HttpClient.withScope(client).get(new URL(path, 'http://localhost'))).pipe(
                            Effect.flatMap(HttpClientResponse.filterStatusOk),
                            Effect.flatMap(({ text }) => text),
                            Effect.scoped,
                            Effect.provide(FetchHttpClient.layer),
                            Effect.provideService(FetchHttpClient.Fetch, (input, init) => (assets === undefined ? Promise.reject(new TypeError(`${app.name} binds no static assets`)) : assets.fetch(new Request(input, init)))),
                            Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, path)),
                        ),
                    options.renderer,
                ).pipe(Layer.merge(FetchHttpClient.layer)),
                router: HttpRouter.middleware<{ provides: WebHost }>()(
                    (effect) =>
                        Effect.provideServiceEffect(
                            effect,
                            WebHost,
                            Effect.map(CloudflareWorker, (execution) => ({
                                waitUntil: (task) => Effect.provideService(CloudflareWorker.waitUntil(task), CloudflareWorker, execution),
                                purge: (tags) =>
                                    UndefinedOr.match(execution.cache, {
                                        onUndefined: () => Effect.void,
                                        onDefined: (cache) =>
                                            Effect.tryPromise({ try: () => cache.purge({ tags: [...tags] }), catch: HostingError.from({ _tag: 'Unavailable' }, 'cache.purge') }).pipe(
                                                Effect.filterOrFail(
                                                    ({ success }) => success,
                                                    ({ errors }) => HostingError.of({ _tag: 'Unavailable' }, 'cache.purge', errors),
                                                ),
                                            ),
                                    }),
                            })),
                        ),
                    { global: true },
                ),
            };
        }),
    ),
    ({ app: { name, cronTriggers }, options, appLayer, state }) =>
        CloudflareWorker.handler(Layer.unwrap(Effect.promise(() => import('@rasm/telemetry/telemetry')).pipe(Effect.map(({ Telemetry }) => Telemetry.layer({ resource: { serviceName: name } })))).pipe(Layer.provideMerge([layer, FetchHttpClient.layer]), Layer.merge(state)), {
            ...options.worker,
            fetchMiddleware: HttpMiddleware.decompression(),
            fetch: appLayer,
            ...(!Record.isEmptyRecord(cronTriggers) && { scheduled: ({ cron }: ScheduledController) => WebHost.trigger(cronTriggers[cron] ?? []) }),
        }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveApp };
