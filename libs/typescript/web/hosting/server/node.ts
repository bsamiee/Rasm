import { createServer } from 'node:http';
import process from 'node:process';
import { layer as nodeCrypto } from '@effect/platform-node/NodeCrypto';
import { layer as fileSystem } from '@effect/platform-node/NodeFileSystem';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, ConfigProvider, Duration, Effect, FiberSet, FileSystem, Function, Layer, Option, Path, type Record, String } from 'effect';
import { HttpMiddleware, HttpRouter, HttpServerRequest, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { NetAddress } from 'effect/net';
import type { WebApp } from '#/app';
import { HostingError } from '#/error';
import { Renderer } from '#/rendering/renderer';
import { mount } from '#/server/mount';

// --- [TYPES] ---------------------------------------------------------------------------

interface ServeOptions<ReadinessErr = never> extends Omit<NonNullable<Parameters<typeof mount<Record.ReadonlyRecord<string, WebApp['env'][string]>, never, never, Layer.Services<ReturnType<Parameters<typeof mount>[2]>>, ReadinessErr>>[3]>, 'draining'> {
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly gracefulShutdownTimeout?: Duration.Input;
    readonly renderer?: Omit<Parameters<typeof Renderer.layer>[0], 'readTemplate'>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDefaultTrustedProxy = (ip: NetAddress.IpAddress): boolean => NetAddress.isLoopback(ip) || (NetAddress.isIpv4Address(ip) ? NetAddress.isPrivate(ip) : NetAddress.isUniqueLocal(ip));
const runtime: Parameters<typeof mount>[1] = {
    sqlite: Effect.fnUntraced(function* (variable) {
        const { SqliteNode } = yield* Effect.promise(() => import('@rasm/database/sqlite-node'));
        return SqliteNode.layerConfig({ filename: Config.NonEmptyString(variable) }).pipe(Layer.provide(fileSystem));
    }),
    bucket: Effect.fnUntraced(function* (variable) {
        const bucket = yield* Config.NonEmptyString(variable);
        const { S3 } = yield* Effect.promise(() => import('@rasm/object-storage/s3'));
        return S3.env(bucket);
    }),
    postgres: Config.Redacted,
};
const resolveStaticRelativePath = (path: Path.Path, resolvedRoot: string, request: HttpServerRequest.HttpServerRequest): Option.Option<string> =>
    HttpServerRequest.toURL(request).pipe(
        Option.flatMap(({ pathname }) => {
            try {
                const decoded = decodeURIComponent(pathname);
                if (decoded.includes('\0')) {
                    return Option.none();
                }
                return path.resolveWithin(resolvedRoot, String.replace(/^\/+/u, '')(decoded));
            } catch {
                return Option.none();
            }
        }),
        Option.map((resolved) => path.relative(resolvedRoot, resolved)),
        Option.filter((relative) => relative !== '' && relative !== 'index.html' && String.toLowerCase(path.extname(relative)) !== '.map' && !relative.split(path.sep).some((segment) => segment.startsWith('.'))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const backgroundTasksLayer = Layer.effect(
    mount.BackgroundTasks,
    Effect.gen(function* () {
        const fibers = yield* FiberSet.make<unknown, never>();
        return {
            waitUntil: (effect) => FiberSet.run(fibers, effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }))).pipe(Effect.asVoid),
        };
    }),
);
const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, ReadinessErr = never>(app: WebApp<E>, routes: Parameters<typeof mount<E, A, Err, Layer.Services<ReturnType<Parameters<typeof mount>[2]>>, ReadinessErr>>[2], options: ServeOptions<ReadinessErr> = {}) => {
    const { assetsRoot, trustedProxies, gracefulShutdownTimeout, renderer: rendererOptions, ...mountOptions } = options;
    const draining = { value: false };
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = path.resolve(assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), 'assets'));
            const readTemplate = (templatePath: string) => {
                const normalized = templatePath === '/' || templatePath.endsWith('/') ? `${String.replace(/^\/+/u, '')(templatePath)}index.html` : String.replace(/^\/+/u, '')(templatePath);
                return Effect.fromOption(path.resolveWithin(root, normalized), HostingError.of({ _tag: 'TemplateUnavailable', status: HttpStatus.fromLiteral('ServiceUnavailable') }, templatePath)).pipe(
                    Effect.flatMap(fs.readFileString),
                    Effect.mapError((cause) => (cause._tag === 'HostingError' ? cause : HostingError.of({ _tag: 'TemplateUnavailable', status: HttpStatus.fromLiteral('ServiceUnavailable') }, templatePath)(cause))),
                );
            };
            const rendererLayer = Renderer.layer({ ...rendererOptions, readTemplate });
            const mounted = mount(app, runtime, routes, {
                ...mountOptions,
                draining: () => draining.value,
            }).pipe(HttpRouter.provideRequest(rendererLayer), Layer.provide(rendererLayer));
            const rootExists = yield* fs.exists(root);
            if (!rootExists) {
                return mounted;
            }
            const [immutableFiles, revalidatedFiles] = yield* Effect.all([HttpStaticServer.make({ root, index: undefined, cacheControl: 'public, max-age=31536000, immutable' }), HttpStaticServer.make({ root, index: undefined, cacheControl: 'public, max-age=0, must-revalidate' })]);
            const notFound = HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NotFound') });
            const serveStatic = (request: HttpServerRequest.HttpServerRequest) =>
                Option.match(resolveStaticRelativePath(path, root, request), {
                    onNone: () => Effect.succeed(notFound),
                    onSome: (relative) => (relative.startsWith(`assets${path.sep}`) || relative.startsWith(`chunks${path.sep}`) ? immutableFiles : revalidatedFiles),
                });
            return Layer.mergeAll(mounted, HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })), HttpRouter.add('GET', '/*', serveStatic));
        }),
    );
    const middleware = Function.flow(HttpMiddleware.baggage, HttpMiddleware.compression({ algorithms: ['zstd', 'br', 'gzip', 'deflate'] }), HttpMiddleware.decompression(), HttpMiddleware.xForwardedHeaders({ trustedProxies: trustedProxies ?? isDefaultTrustedProxy }));
    const platformServices = Layer.mergeAll(nodeCrypto, layerNodeHttpOptions({ keepAlive: true }), backgroundTasksLayer);
    const env = ConfigProvider.fromEnv();
    const telemetry = NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(env.pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(env)))));
    const serverConfig = layerConfig(
        () =>
            createServer({
                keepAliveTimeout: Duration.toMillis('65 seconds'),
                headersTimeout: Duration.toMillis('66 seconds'),
            }),
        {
            port: Config.Port('PORT'),
            host: Config.NonEmptyString('HOST').pipe(Config.withDefault(undefined)),
            gracefulShutdownTimeout: Config.succeed(gracefulShutdownTimeout),
        },
    );
    return HttpRouter.serve(application.pipe(HttpRouter.provideRequest(platformServices), Layer.provide(platformServices)), { middleware }).pipe(
        Layer.tap(() =>
            Effect.addFinalizer(() =>
                Effect.sync(() => {
                    draining.value = true;
                }),
            ),
        ),
        Layer.provide(serverConfig),
        Layer.provide(telemetry),
        Layer.launch,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
