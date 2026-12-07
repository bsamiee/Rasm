import { createServer } from 'node:http';
import process from 'node:process';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, ConfigProvider, type Context, Duration, Effect, FiberSet, FileSystem, Function, Layer, Path } from 'effect';
import { HttpMiddleware, HttpRouter, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import { WebApp } from '#/app';
import { Renderer } from '#/html/renderer';
import { mount } from '#/http/mount';

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = Function.flow(
    mount(({ options }) =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = path.resolve(options.assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), WebApp.bundle.assets));
            return {
                runtime: {
                    sqlite: (variable: string) =>
                        Effect.map(
                            Effect.promise(() => import('@rasm/database/sqlite-node')),
                            ({ SqliteNode }) => SqliteNode.layerConfig(Config.all({ filename: Config.NonEmptyString(variable) })).pipe(Layer.provide(Layer.succeed(FileSystem.FileSystem, fs))),
                        ),
                    bucket: (variable: string) => Effect.all([Config.NonEmptyString(variable), Effect.promise(() => import('@rasm/object-storage/s3'))]).pipe(Effect.map(([bucket, { S3 }]) => S3.env(bucket))),
                    postgres: Config.Redacted,
                },
                services: Layer.merge(Renderer.fromFileSystem(root, options.renderer), layerNodeHttpOptions({ keepAlive: true })),
                router: Layer.mergeAll(
                    HttpRouter.middleware<{ provides: Context.Service.Identifier<typeof mount.BackgroundTasks> }>()(mount.BackgroundTasks.pipe(Effect.map((tasks) => (effect) => Effect.provideService(effect, mount.BackgroundTasks, tasks))), { global: true }),
                    HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })),
                    HttpStaticServer.layer({ root, index: undefined, cacheControl: 'public, max-age=0, must-revalidate' }),
                    ...[WebApp.bundle.assets, WebApp.bundle.chunks].map((folder) => HttpStaticServer.layer({ root: path.join(root, folder), prefix: `/${folder}`, index: undefined, cacheControl: `public, max-age=${Duration.toSeconds(Duration.days(365))}, immutable` })),
                ),
            };
        }),
    ),
    ({ app, options, draining, served }) =>
        Layer.unwrap(
            Effect.gen(function* () {
                const fibers = yield* FiberSet.make<unknown, never>();
                return served.pipe(
                    Layer.provide(Layer.succeed(mount.BackgroundTasks, { waitUntil: (effect) => FiberSet.run(fibers, effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }))).pipe(Effect.asVoid) })),
                    Layer.tap(() => Effect.addFinalizer(Function.constant(FiberSet.awaitEmpty(fibers).pipe(Effect.timeoutOption(options.gracefulShutdownTimeout ?? Duration.seconds(20)), Effect.asVoid)))),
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
            Layer.provide(layerConfig(createServer, { port: Config.Port('PORT'), host: Config.NonEmptyString('HOST').pipe(Config.withDefault(undefined)), gracefulShutdownTimeout: Config.succeed(options.gracefulShutdownTimeout) })),
            Layer.provide(NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(ConfigProvider.fromEnv().pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(ConfigProvider.fromEnv())))))),
            Layer.launch,
        ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
