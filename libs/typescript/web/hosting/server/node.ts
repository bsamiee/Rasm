import { createServer } from 'node:http';
import process from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { CacheControl } from '@rasm/http/message/cache-control';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Config, ConfigProvider, Duration, Effect, FiberSet, FileSystem, Function, Layer, Path, type Predicate, Record, Result, Schedule, Schema } from 'effect';
import { HttpMiddleware, HttpRouter, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import { PersistedQueue, RateLimiter } from 'effect/persistence';
import { App } from '#/app';
import { HostingError } from '#/errors';
import { Renderer } from '#/html/renderer';
import { Mount } from '#/mount';

// --- [MODELS] --------------------------------------------------------------------------

const Listen = Config.schema(
    Schema.Struct({ HOST: Schema.optionalKey(Schema.NonEmptyString), PORT: Schema.Port }).check(
        Schema.makeFilter(({ HOST, PORT }) => PORT !== 0 || (HOST !== undefined && Result.match(NetAddress.ipFromString(HOST), { onSuccess: NetAddress.isLoopback, onFailure: Function.constFalse })), {
            expected: 'a nonzero port or port 0 with an explicit loopback IP address',
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const encodePolicy = Schema.encodeEffect(CacheControl);

const serve = Function.flow(
    Mount.make(({ app, options }) =>
        Effect.gen(function* () {
            const [fs, path, cacheControl] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.all(Record.map(app.cache, (policy) => encodePolicy(policy))).pipe(Effect.orDie)]);
            const root = path.resolve(options.assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), App.bundle.assets));
            const sqlite = (variable: string) =>
                Effect.map(
                    Effect.promise(() => import('@rasm/database/dialects/sqlite/node')),
                    ({ SqliteNode }) => SqliteNode.layerConfig(Config.all({ filename: Config.NonEmptyString(variable) })).pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, fs))),
                );
            return {
                runtime: {
                    sqlite,
                    bucket: (variable: string) => Effect.all([Config.NonEmptyString(variable), Effect.promise(() => import('@rasm/object-storage/providers/s3'))]).pipe(Effect.map(([bucket, { S3 }]) => S3.env(bucket))),
                    postgres: Config.Redacted,
                    rateLimit: (variable: string, { limit, period }: { readonly limit: number; readonly period: number }) =>
                        RateLimiter.make.pipe(
                            Effect.provide(RateLimiter.layerStoreMemory),
                            Effect.map((limiter) => (key: string) => limiter.consume({ key, limit, window: Duration.seconds(period), onExceeded: 'fail' }).pipe(Effect.mapError(HostingError.from({ _tag: 'Limited' }, variable)), Effect.asVoid)),
                        ),
                    cluster: (binding: Predicate.Refinement.Out<typeof App.clustered>, variable: string) =>
                        App.Binding.$is('Queue')(binding)
                            ? Effect.map(sqlite(variable), (database) => PersistedQueue.layer.pipe(Layer.merge(PersistedQueue.layerCleanup()), Layer.provide(PersistedQueue.layerStoreSql()), Layer.provide(database)))
                            : Effect.fail(HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`)),
                },
                services: Renderer.make({ root, fileSystem: fs, path }, options.renderer).pipe(Layer.effect(Renderer), Layer.merge(layerNodeHttpOptions({ keepAlive: true }))),
                router: Layer.mergeAll(
                    HttpRouter.middleware<{ provides: Mount }>()(Mount.pipe(Effect.map((tasks) => (effect) => Effect.provideService(effect, Mount, tasks))), { global: true }),
                    HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })),
                    HttpStaticServer.layer({ root, index: undefined, cacheControl: cacheControl.publicAsset }),
                    ...[App.bundle.assets, App.bundle.chunks].map((folder) => HttpStaticServer.layer({ root: path.join(root, folder), prefix: `/${folder}`, index: undefined, cacheControl: cacheControl.hashedAsset })),
                ),
            };
        }),
    ),
    ({ app, options, draining, served, schedules }) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const fibers = yield* FiberSet.make<unknown, never>();
                return Layer.effectDiscard(Effect.forEach(Record.toEntries(app.schedules), ([name, expression]) => Mount.trigger([name]).pipe(Effect.ignore({ log: 'Error' }), Effect.schedule(Schedule.cron(expression)), Effect.forkScoped), { discard: true })).pipe(
                    Layer.provideMerge(served),
                    Layer.provide(Layer.succeed(Mount, { waitUntil: (effect) => effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }), FiberSet.run(fibers), Effect.asVoid) })),
                    Layer.provide(schedules),
                    Layer.tap(() => fibers.pipe(FiberSet.awaitEmpty, Effect.timeoutOption(options.gracefulShutdownTimeout ?? Duration.seconds(20)), Effect.asVoid, Function.constant, Effect.addFinalizer)),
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
            Layer.tap(() => Effect.addFinalizer(() => draining)),
            Layer.provide(layerConfig(createServer, Listen.pipe(Config.map(({ HOST, PORT }) => ({ host: HOST, port: PORT, gracefulShutdownTimeout: options.gracefulShutdownTimeout }))))),
            Layer.provide(NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(ConfigProvider.fromEnv().pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(ConfigProvider.fromEnv())))))),
            Layer.launch,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
