import { createServer } from 'node:http';
import process from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { nodeConfigProvider } from '@rasm/process/config-provider.node';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, Config, ConfigProvider, Duration, Effect, FiberSet, FileSystem, Function, Layer, Option, Path, Record, Result, Schedule, Schema, String, Struct } from 'effect';
import { ClusterWorkflowEngine, SingleRunner } from 'effect/cluster';
import { Digest } from 'effect/crypto';
import { HttpMiddleware, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import { KeyValueStore, PersistedQueue, RateLimiter } from 'effect/persistence';
import type { SqlClient } from 'effect/sql';
import { App } from '#/app';
import { HostingError } from '#/errors';
import { WebHost } from '#/host';
import { HtmlRenderer } from '#/html/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

const ListenConfig = Config.schema(
    Schema.Struct({ HOST: Schema.optionalKey(Schema.NonEmptyString), PORT: Schema.Port }).check(
        Schema.makeFilter(({ HOST, PORT }) => PORT !== 0 || (HOST !== undefined && Result.match(NetAddress.ipFromString(HOST), { onSuccess: NetAddress.isLoopback, onFailure: Function.constFalse })), { expected: 'a nonzero port or port 0 with an explicit loopback IP address' }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePath = Option.liftThrowable(decodeURIComponent);

// --- [COMPOSITION] ---------------------------------------------------------------------

const queue = PersistedQueue.layer.pipe(Layer.merge(PersistedQueue.layerCleanup()), Layer.provide(PersistedQueue.layerStoreSql()));
const assetsRoot = (path: Path.Path, folder?: string) => path.resolve(folder ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), App.bundle.assets));

const assetFiles = ({ cache }: App, folder?: string) =>
    Effect.gen(function* () {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const root = assetsRoot(path, folder);
        const names = yield* fs.readDirectory(root, { recursive: true }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
        const { publicAsset, hashedAsset } = yield* Effect.all(Record.map(Struct.pick(cache, ['publicAsset', 'hashedAsset']), ({ header }) => HttpStaticServer.make({ root, index: undefined, cacheControl: header })));
        const files = Record.fromEntries([
            ...names.map((name) => [['', ...String.split(name, path.sep)].join('/'), name.startsWith(`${App.bundle.assets}${path.sep}`) ? hashedAsset : publicAsset] as const),
            ['/index.html', Effect.succeed(HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') }))] as const,
        ]);
        const find = ({ method, url }: HttpServerRequest.HttpServerRequest) => (method === 'GET' || method === 'HEAD' ? Option.flatMap(decodePath(String.split(url, '?')[0]), (name) => Record.get(files, name)) : Option.none());
        return HttpRouter.middleware((httpEffect) => HttpServerRequest.HttpServerRequest.use((request) => Option.match(find(request), { onNone: () => httpEffect, onSome: Effect.catchReason('HttpServerError', 'RouteNotFound', () => httpEffect) })), { global: true });
    }).pipe(Layer.unwrap);

const cluster = Layer.provideMerge(ClusterWorkflowEngine.layer, SingleRunner.layer({ runnerStorage: 'memory' }));

const serveApp = Function.flow(
    WebHost.runtime(({ options }) =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = assetsRoot(path, options.assetsRoot);
            const filesystem = Layer.merge(Layer.succeed(FileSystem.FileSystem, fs), Layer.succeed(Path.Path, path));
            const sqlite = ({ variable }: { readonly variable: string }) =>
                Effect.map(
                    Effect.promise(() => import('@rasm/database/dialects/sqlite/node')),
                    ({ SqliteNode }) => SqliteNode.layerConfig(Config.all({ filename: Config.NonEmptyString(variable) })).pipe(Layer.provide(filesystem)),
                );
            const withDatabase = <A, E>(layer: Layer.Layer<A, E, SqlClient.SqlClient | Digest.Digest>) =>
                Function.flow(
                    sqlite,
                    Effect.map((database) => Layer.provide(layer, [database, Digest.layerWebCrypto])),
                );
            return {
                bindings: {
                    Sqlite: sqlite,
                    Bucket: ({ variable }: { readonly variable: string }) =>
                        Effect.map(
                            Effect.promise(() => Promise.all([import('@rasm/object-storage/providers/s3'), import('@rasm/object-storage/signature-v4')])),
                            ([{ S3 }, { SignatureV4 }]) => S3.layerConfig(Config.all({ bucket: Config.NonEmptyString(variable), ...SignatureV4.environment })),
                        ),
                    Postgres: ({ variable }: { readonly variable: string }) => Config.Redacted(variable),
                    Kv: withDatabase(KeyValueStore.layerSql()),
                    Queue: withDatabase(queue),
                    Workflow: withDatabase(cluster),
                    DurableObject: withDatabase(Layer.merge(queue, cluster)),
                    RateLimit: ({ variable, limit, period }: Parameters<typeof App.Binding.RateLimit>[0] & { readonly variable: string }) =>
                        RateLimiter.make.pipe(
                            Effect.provide(RateLimiter.layerStoreMemory),
                            Effect.map((limiter) => {
                                const window = Duration.seconds(period);
                                return (key: string) =>
                                    limiter.consume({ key, limit, window, onExceeded: 'fail' }).pipe(
                                        Effect.mapError((error) => HostingError.of(error.reason._tag === 'RateLimitExceeded' ? { _tag: 'RateLimited', retryAfter: error.reason.retryAfter } : { _tag: 'Unavailable' }, variable, error)),
                                        Effect.asVoid,
                                    );
                            }),
                        ),
                },
                services: HtmlRenderer.layer(
                    (template: string) => Effect.fromOption(path.resolveWithin(root, String.replace(/^\/+/v, '')(template.endsWith('/') ? `${template}index.html` : template))).pipe(Effect.flatMap(fs.readFileString), Effect.mapError(HostingError.from({ _tag: 'Unavailable' }, template))),
                    options.renderer,
                ).pipe(Layer.merge(layerNodeHttpOptions({ keepAlive: true }))),
                router: HttpRouter.middleware<{ provides: WebHost }>()(WebHost.pipe(Effect.map((host) => (effect) => Effect.provideService(effect, WebHost, host))), { global: true }),
            };
        }),
    ),
    ({ app, options, appLayer, state }) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const fibers = yield* FiberSet.make<unknown, never>();
                return Layer.effectDiscard(Effect.forEach(Record.toEntries(app.schedules), ([name, schedule]) => WebHost.trigger([name]).pipe(Effect.ignore({ log: 'Error' }), Effect.schedule(Schedule.cron(schedule)), Effect.forkScoped), { discard: true })).pipe(
                    Layer.merge(assetFiles(app, options.assetsRoot)),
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
            Layer.provide(layerConfig(createServer, ListenConfig.pipe(Config.map(({ HOST, PORT }) => ({ host: HOST, port: PORT, gracefulShutdownTimeout: app.gracefulShutdownTimeout }))))),
            Layer.provide(NodeTelemetry.layerConfig(NodeTelemetry.environment({ resource: { serviceName: app.name } })).pipe(Layer.provide(ConfigProvider.layer(nodeConfigProvider({ name: app.name }))))),
            Layer.launch,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveApp };
