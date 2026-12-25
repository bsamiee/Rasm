import { createServer } from 'node:http';
import process from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { CacheControl } from '@rasm/http/message/cache-control';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, ConfigProvider, Duration, Effect, FiberSet, FileSystem, Function, Layer, Path, Record, Ref, Result, Schedule, Schema, String } from 'effect';
import { ClusterWorkflowEngine, SingleRunner } from 'effect/cluster';
import { Digest } from 'effect/crypto';
import { HttpMiddleware, HttpRouter, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import { KeyValueStore, PersistedQueue, RateLimiter } from 'effect/persistence';
import type { SqlClient } from 'effect/sql';
import { App } from '#/app';
import { HostingError } from '#/errors';
import { WebHost, WebHostState } from '#/host';
import { HtmlRenderer } from '#/html/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

const Listen = Config.schema(
    Schema.Struct({ HOST: Schema.optionalKey(Schema.NonEmptyString), PORT: Schema.Port }).check(
        Schema.makeFilter(({ HOST, PORT }) => PORT !== 0 || (HOST !== undefined && Result.match(NetAddress.ipFromString(HOST), { onSuccess: NetAddress.isLoopback, onFailure: Function.constFalse })), { expected: 'a nonzero port or port 0 with an explicit loopback IP address' }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePolicy = Schema.encodeEffect(CacheControl);

// --- [COMPOSITION] ---------------------------------------------------------------------

const queue = PersistedQueue.layer.pipe(Layer.merge(PersistedQueue.layerCleanup()), Layer.provide(PersistedQueue.layerStoreSql()));
const cluster = Layer.provideMerge(ClusterWorkflowEngine.layer, SingleRunner.layer({ runnerStorage: 'memory' }));

const serveApp = Function.flow(
    WebHost.make(({ app, options }) =>
        Effect.gen(function* () {
            const [fs, path, cacheControl] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.all(Record.map(app.cache, (policy) => encodePolicy(policy))).pipe(Effect.orDie)]);
            const root = path.resolve(options.assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), App.bundle.assets));
            return {
                bindings: (variable: string) => {
                    const sqlite = Effect.map(
                        Effect.promise(() => import('@rasm/database/dialects/sqlite/node')),
                        ({ SqliteNode }) => SqliteNode.layerConfig(Config.all({ filename: Config.NonEmptyString(variable) })).pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, fs))),
                    );
                    const stored = <A, E>(layer: Layer.Layer<A, E, SqlClient.SqlClient | Digest.Digest>) => Effect.map(sqlite, (database) => Layer.provide(layer, [database, Digest.layerWebCrypto]));
                    return {
                        Sqlite: () => sqlite,
                        Bucket: () => Effect.all([Config.NonEmptyString(variable), Effect.promise(() => import('@rasm/object-storage/providers/s3'))]).pipe(Effect.map(([bucket, { S3 }]) => S3.env(bucket))),
                        Postgres: () => Config.Redacted(variable),
                        Kv: () => stored(KeyValueStore.layerSql()),
                        Queue: () => stored(queue),
                        Workflow: () => stored(cluster),
                        DurableObject: () => stored(queue.pipe(Layer.merge(cluster))),
                        RateLimit: ({ limit, period }: Parameters<typeof App.Binding.RateLimit>[0]) =>
                            RateLimiter.make.pipe(
                                Effect.provide(RateLimiter.layerStoreMemory),
                                Effect.map((limiter) => (key: string) => limiter.consume({ key, limit, window: Duration.seconds(period), onExceeded: 'fail' }).pipe(Effect.mapError(HostingError.from({ _tag: 'RateLimited' }, variable)), Effect.asVoid)),
                            ),
                    };
                },
                services: HtmlRenderer.make(
                    (template: string) => Effect.fromOption(path.resolveWithin(root, String.replace(/^\/+/v, '')(template.endsWith('/') ? `${template}index.html` : template))).pipe(Effect.flatMap(fs.readFileString), Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, template))),
                    options.renderer,
                ).pipe(Layer.effect(HtmlRenderer), Layer.merge(layerNodeHttpOptions({ keepAlive: true }))),
                router: Layer.mergeAll(
                    HttpRouter.middleware<{ provides: WebHost }>()(WebHost.pipe(Effect.map((host) => (effect) => Effect.provideService(effect, WebHost, host))), { global: true }),
                    HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })),
                    HttpStaticServer.layer({ root, index: undefined, cacheControl: cacheControl.publicAsset }),
                    ...[App.bundle.assets, App.bundle.chunks].map((folder) => HttpStaticServer.layer({ root: path.join(root, folder), prefix: `/${folder}`, index: undefined, cacheControl: cacheControl.hashedAsset })),
                ),
            };
        }),
    ),
    ({ app, options, appLayer, state }) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const fibers = yield* FiberSet.make<unknown, never>();
                return Layer.effectDiscard(Effect.forEach(Record.toEntries(app.schedules), ([name, expression]) => WebHost.trigger([name]).pipe(Effect.ignore({ log: 'Error' }), Effect.schedule(Schedule.cron(expression)), Effect.forkScoped), { discard: true })).pipe(
                    Layer.provideMerge(appLayer),
                    Layer.provide(Layer.succeed(WebHost, { waitUntil: (effect) => effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }), FiberSet.run(fibers), Effect.asVoid) })),
                    Layer.tap(() => fibers.pipe(FiberSet.awaitEmpty, Effect.timeoutOption(app.gracefulShutdownTimeout), Effect.asVoid, Function.constant, Effect.addFinalizer)),
                );
            }),
        ).pipe(
            (application) =>
                HttpRouter.serve(application, {
                    middleware: Function.flow(
                        HttpMiddleware.baggage,
                        HttpMiddleware.compression({ algorithms: ['zstd', 'br', 'gzip', 'deflate'] }),
                        HttpMiddleware.decompression(),
                        HttpMiddleware.xForwardedHeaders({ trustedProxies: options.trustedProxies ?? ((ip) => NetAddress.isLoopback(ip) || (NetAddress.isIpv4Address(ip) ? NetAddress.isPrivate(ip) : NetAddress.isUniqueLocal(ip))) }),
                    ),
                }),
            Layer.tap(() => WebHostState.use(({ draining }) => Effect.addFinalizer(() => Ref.set(draining, true)))),
            Layer.provide(state),
            Layer.provide(layerConfig(createServer, Listen.pipe(Config.map(({ HOST, PORT }) => ({ host: HOST, port: PORT, gracefulShutdownTimeout: app.gracefulShutdownTimeout }))))),
            Layer.provide(NodeTelemetry.layer({ resource: { serviceName: app.name } }).pipe(Layer.provide(ConfigProvider.layer(NodeTelemetry.configProvider(app.name))))),
            Layer.launch,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveApp };
