import { createServer } from 'node:http';
import process from 'node:process';
import { layer as nodeCrypto } from '@effect/platform-node/NodeCrypto';
import { layer as fileSystem } from '@effect/platform-node/NodeFileSystem';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, ConfigProvider, Duration, Effect, FiberSet, FileSystem, Function, Layer, Option, Path, type Record, String, Struct } from 'effect';
import { HttpMiddleware, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import { WebApp } from '#/app';
import { mount } from '#/http/mount';
import { Renderer } from '#/react/renderer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime: Parameters<typeof mount>[1] = {
    sqlite: (variable) =>
        Effect.map(
            Effect.promise(() => import('@rasm/database/sqlite-node')),
            ({ SqliteNode }) => SqliteNode.layerConfig({ filename: Config.NonEmptyString(variable) }).pipe(Layer.provide(fileSystem)),
        ),
    bucket: Effect.fnUntraced(function* (variable) {
        const bucket = yield* Config.NonEmptyString(variable);
        const { S3 } = yield* Effect.promise(() => import('@rasm/object-storage/s3'));
        return S3.env(bucket);
    }),
    postgres: Config.Redacted,
};
const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, ReadinessErr = never>(
    app: WebApp<E>,
    routes: Parameters<typeof mount<E, A, Err>>[2],
    options: Omit<NonNullable<Parameters<typeof mount>[3]>, 'draining' | 'readiness'> & {
        readonly readiness?: Effect.Effect<void, ReadinessErr>;
        readonly assetsRoot?: string;
        readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
        readonly gracefulShutdownTimeout?: Duration.Input;
        readonly renderer?: Parameters<typeof Renderer.fromFileSystem>[1];
    } = {},
) => {
    const { assetsRoot, trustedProxies, gracefulShutdownTimeout, renderer: rendererOptions, ...mountOptions } = options;
    const draining = { value: false };
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = path.resolve(assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), WebApp.bundle.assets));
            const rendererLayer = Renderer.fromFileSystem(root, rendererOptions);
            const mounted = mount(app, runtime, routes, {
                ...mountOptions,
                draining: () => draining.value,
            }).pipe(HttpRouter.provideRequest(rendererLayer), Layer.provide(rendererLayer));
            const rootExists = yield* fs.exists(root);
            if (!rootExists) {
                return mounted;
            }
            const [immutableFiles, revalidatedFiles] = yield* Effect.all([HttpStaticServer.make({ root, index: undefined, cacheControl: `public, max-age=${Duration.toSeconds(Duration.days(365))}, immutable` }), HttpStaticServer.make({ root, index: undefined, cacheControl: 'public, max-age=0, must-revalidate' })]);
            const notFound = Effect.succeed(HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NotFound') }));
            const decodePathname = Option.liftThrowable(decodeURIComponent);
            const serveStatic = (request: HttpServerRequest.HttpServerRequest) =>
                HttpServerRequest.toURL(request).pipe(
                    Option.map(Struct.get('pathname')),
                    Option.flatMap(decodePathname),
                    Option.filter((decoded) => !decoded.includes('\0')),
                    Option.flatMap((decoded) => path.resolveWithin(root, String.replace(/^\/+/u, '')(decoded))),
                    Option.map((resolved) => path.relative(root, resolved)),
                    Option.filter((relative) => relative !== '' && relative !== 'index.html' && String.toLowerCase(path.extname(relative)) !== '.map' && !relative.split(path.sep).some(String.startsWith('.'))),
                    Option.map((relative) => {
                        const target = relative.startsWith(`${WebApp.bundle.assets}${path.sep}`) || relative.startsWith(`${WebApp.bundle.chunks}${path.sep}`) ? immutableFiles : revalidatedFiles;
                        const canonicalUrl = `/${relative.split(path.sep).map(encodeURIComponent).join('/')}`;
                        return Effect.provideService(target, HttpServerRequest.HttpServerRequest, request.modify({ url: canonicalUrl }));
                    }),
                    Option.getOrElse(Function.constant(notFound)),
                );
            return Layer.mergeAll(mounted, HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })), HttpRouter.add('GET', '/*', serveStatic));
        }),
    );
    const backgroundTasksLayer = Layer.effect(
        mount.BackgroundTasks,
        Effect.gen(function* () {
            const fibers = yield* FiberSet.make<unknown, never>();
            yield* fibers.pipe(FiberSet.awaitEmpty, Effect.timeoutOption(gracefulShutdownTimeout ?? Duration.seconds(20)), Function.constant, Effect.addFinalizer);
            return {
                waitUntil: (effect) => FiberSet.run(fibers, effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }))).pipe(Effect.asVoid),
            };
        }),
    );
    const middleware = Function.flow(
        HttpMiddleware.baggage,
        HttpMiddleware.compression({ algorithms: ['zstd', 'br', 'gzip', 'deflate'] }),
        HttpMiddleware.decompression(),
        HttpMiddleware.xForwardedHeaders({
            trustedProxies: trustedProxies ?? ((ip) => NetAddress.isLoopback(ip) || (NetAddress.isIpv4Address(ip) ? NetAddress.isPrivate(ip) : NetAddress.isUniqueLocal(ip))),
        }),
    );
    const platformServices = Layer.mergeAll(nodeCrypto, layerNodeHttpOptions({ keepAlive: true }), backgroundTasksLayer);
    const env = ConfigProvider.fromEnv();
    const telemetry = NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(env.pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(env)))));
    const serverConfig = layerConfig(createServer, {
        port: Config.Port('PORT'),
        host: Config.NonEmptyString('HOST').pipe(Config.withDefault(undefined)),
        gracefulShutdownTimeout: Config.succeed(gracefulShutdownTimeout),
    });
    return HttpRouter.serve(application.pipe(HttpRouter.provideRequest(platformServices), Layer.provide(platformServices)), { middleware }).pipe(
        Layer.tap(
            Function.constant(
                Effect.addFinalizer(
                    Function.constant(
                        Effect.sync(() => {
                            draining.value = true;
                        }),
                    ),
                ),
            ),
        ),
        Layer.provide(serverConfig),
        Layer.provide(telemetry),
        Layer.launch,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
