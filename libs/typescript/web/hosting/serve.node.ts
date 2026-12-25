import { createServer } from 'node:http';
import process from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Config, ConfigProvider, Duration, Effect, FiberSet, FileSystem, Function, Layer, Path, Record, Result, Schedule, Schema, String, Struct } from 'effect';
import { ClusterWorkflowEngine, SingleRunner } from 'effect/cluster';
import { Digest } from 'effect/crypto';
import { HttpMiddleware, HttpRouter, HttpServerRespondable, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import { KeyValueStore, PersistedQueue, RateLimiter } from 'effect/persistence';
import type { SqlClient } from 'effect/sql';
import { App } from '#/app';
import { HostingError } from '#/errors';
import { WebHost } from '#/host';
import { HtmlRenderer } from '#/html/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

const Listen = Config.schema(
    Schema.Struct({ HOST: Schema.optionalKey(Schema.NonEmptyString), PORT: Schema.Port }).check(
        Schema.makeFilter(({ HOST, PORT }) => PORT !== 0 || (HOST !== undefined && Result.match(NetAddress.ipFromString(HOST), { onSuccess: NetAddress.isLoopback, onFailure: Function.constFalse })), { expected: 'a nonzero port or port 0 with an explicit loopback IP address' }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPOSITION] ---------------------------------------------------------------------

const queue = PersistedQueue.layer.pipe(Layer.merge(PersistedQueue.layerCleanup()), Layer.provide(PersistedQueue.layerStoreSql()));
const cluster = Layer.provideMerge(ClusterWorkflowEngine.layer, SingleRunner.layer({ runnerStorage: 'memory' }));

const serveApp = Function.flow(
    WebHost.runtime(({ app, options }) =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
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
                        Bucket: () =>
                            Effect.map(Effect.all([Effect.promise(() => import('@rasm/object-storage/providers/s3')), Effect.promise(() => import('@rasm/object-storage/signature-v4'))]), ([{ S3 }, { SignatureV4 }]) => S3.layerConfig(Config.all({ bucket: Config.NonEmptyString(variable), ...SignatureV4.environment }))),
                        Postgres: () => Config.Redacted(variable),
                        Kv: () => stored(KeyValueStore.layerSql()),
                        Queue: () => stored(queue),
                        Workflow: () => stored(cluster),
                        DurableObject: () => stored(queue.pipe(Layer.merge(cluster))),
                        RateLimit: ({ limit, period }: Parameters<typeof App.Binding.RateLimit>[0]) =>
                            RateLimiter.make.pipe(
                                Effect.provide(RateLimiter.layerStoreMemory),
                                Effect.map(
                                    (limiter) => (key: string) =>
                                        limiter.consume({ key, limit, window: Duration.seconds(period), onExceeded: 'fail' }).pipe(
                                            Effect.mapError((error) => HostingError.of(error.reason._tag === 'RateLimitExceeded' ? { _tag: 'RateLimited', retryAfter: error.reason.retryAfter } : { _tag: 'Unavailable' }, variable, error)),
                                            Effect.asVoid,
                                        ),
                                ),
                            ),
                    };
                },
                services: HtmlRenderer.layer(
                    (template: string) => Effect.fromOption(path.resolveWithin(root, String.replace(/^\/+/v, '')(template.endsWith('/') ? `${template}index.html` : template))).pipe(Effect.flatMap(fs.readFileString), Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, template))),
                    options.renderer,
                ).pipe(Layer.merge(layerNodeHttpOptions({ keepAlive: true }))),
                router: Layer.mergeAll(
                    HttpRouter.middleware<{ provides: WebHost }>()(WebHost.pipe(Effect.map((host) => (effect) => Effect.provideService(effect, WebHost, host))), { global: true }),
                    HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })),
                    HttpRouter.addAll(
                        Effect.gen(function* () {
                            const files = yield* fs.readDirectory(root, { recursive: true }).pipe(
                                Effect.flatMap(Effect.filter((file) => Effect.map(fs.stat(path.join(root, file)), ({ type }) => type === 'File' && file !== 'index.html'), { concurrency: 'unbounded' })),
                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])),
                            );
                            const serve = yield* Effect.all(Record.map(Struct.pick(app.cache, ['publicAsset', 'hashedAsset']), ({ header }) => Effect.map(HttpStaticServer.make({ root, index: undefined, cacheControl: header }), Effect.catch(HttpServerRespondable.toResponse))));
                            return files.map((file) => {
                                const segments = String.split(file, path.sep);
                                return HttpRouter.route('GET', `/${segments.join('/').replaceAll(':', '::')}`, serve[[App.bundle.assets, App.bundle.chunks].some((folder) => folder === segments[0]) ? 'hashedAsset' : 'publicAsset']);
                            });
                        }),
                    ),
                ),
            };
        }),
    ),
    ({ app, options, appLayer, state }) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const fibers = yield* FiberSet.make<unknown, never>();
                return Layer.effectDiscard(Effect.forEach(Record.toEntries(app.schedules), ([name, schedule]) => WebHost.trigger([name]).pipe(Effect.ignore({ log: 'Error' }), Effect.schedule(Schedule.cron(schedule)), Effect.forkScoped), { discard: true })).pipe(
                    Layer.provideMerge(appLayer),
                    Layer.provide(Layer.succeed(WebHost, { waitUntil: (effect) => effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }), FiberSet.run(fibers), Effect.asVoid), purge: () => Effect.void })),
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
            Layer.tap(() => Effect.addFinalizer(() => WebHost.drain)),
            Layer.provide(state),
            Layer.provide(layerConfig(createServer, Listen.pipe(Config.map(({ HOST, PORT }) => ({ host: HOST, port: PORT, gracefulShutdownTimeout: app.gracefulShutdownTimeout }))))),
            Layer.provide(NodeTelemetry.layerConfig(NodeTelemetry.environment({ resource: { serviceName: app.name } })).pipe(Layer.provide(ConfigProvider.layer(NodeTelemetry.configProvider(app.name))))),
            Layer.launch,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveApp };
