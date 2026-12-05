import { createServer } from 'node:http';
import { dirname } from 'node:path';
import process from 'node:process';
import { layer as nodeCrypto } from '@effect/platform-node/NodeCrypto';
import { layer as fileSystem } from '@effect/platform-node/NodeFileSystem';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, ConfigProvider, type Duration, Effect, FiberSet, FileSystem, Function, Layer, Option, Path, type Record, String } from 'effect';
import { HttpMiddleware, HttpRouter, type HttpServerRequest, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { IpNetwork } from 'effect/net';
import type { WebApp } from '#/app';
import { HostingError } from '#/error';
import { Security } from '#/security';
import { mount } from '#/server/mount';

// --- [TYPES] ---------------------------------------------------------------------------

type Served = Layer.Services<ReturnType<Parameters<typeof mount>[2]>>;
interface ServeOptions extends Omit<NonNullable<Parameters<typeof mount>[3]>, 'renderer' | 'draining'> {
    readonly assetsRoot?: string;
    readonly trustedProxies?: readonly IpNetwork.IpNetwork[];
    readonly gracefulShutdownTimeout?: Duration.Input;
    readonly renderer?: Omit<NonNullable<NonNullable<Parameters<typeof mount>[3]>['renderer']>, 'readTemplate'>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TRUSTED_PROXIES = [IpNetwork.fromStringUnsafe('127.0.0.0/8'), IpNetwork.fromStringUnsafe('::1/128'), IpNetwork.fromStringUnsafe('10.0.0.0/8'), IpNetwork.fromStringUnsafe('172.16.0.0/12'), IpNetwork.fromStringUnsafe('192.168.0.0/16'), IpNetwork.fromStringUnsafe('fc00::/7')] as const;
const KEEP_ALIVE_TIMEOUT_MS = 65_000;
const HEADERS_TIMEOUT_MS = 66_000;
const IMMUTABLE_CACHE_CONTROL = 'public, max-age=31536000, immutable';
const REVALIDATE_CACHE_CONTROL = 'public, max-age=0, must-revalidate';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runtime: Parameters<typeof mount>[1] = {
    sqlite: Effect.fnUntraced(function* (variable: string) {
        const { SqliteNode } = yield* Effect.promise(() => import('@rasm/database/sqlite-node'));
        return SqliteNode.layerConfig({ filename: Config.NonEmptyString(variable) }).pipe(Layer.provide(fileSystem));
    }),
    bucket: Effect.fnUntraced(function* (variable: string) {
        const bucket = yield* Config.NonEmptyString(variable);
        const { S3 } = yield* Effect.promise(() => import('@rasm/object-storage/s3'));
        return S3.env(bucket);
    }),
    postgres: Config.Redacted,
};
const isBlockedStaticPath = (url: string): boolean => {
    const pathname = mount.pathnameOf(url);
    return pathname.endsWith('.map') || pathname.split('/').some((segment) => segment.startsWith('.') && segment.length > 1);
};
const backgroundTasksLayer = Layer.effect(
    mount.BackgroundTasks,
    Effect.gen(function* () {
        const fibers = yield* FiberSet.make<unknown, never>();
        return {
            waitUntil: (effect) => FiberSet.run(fibers, effect.pipe(Effect.tapCause(Effect.logError), Effect.ignore, Effect.scoped)).pipe(Effect.asVoid),
        };
    }),
);
const staticAssetRoutes = (root: string) =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        if (!(yield* fs.exists(root))) {
            return Layer.empty;
        }
        const publicFiles = yield* HttpStaticServer.make({ root, index: undefined });
        const serveStatic = (request: HttpServerRequest.HttpServerRequest) => {
            if (isBlockedStaticPath(request.url)) {
                return Effect.succeed(HttpServerResponse.empty({ status: HttpStatus.fromLiteral('NotFound') }));
            }
            const pathname = mount.pathnameOf(request.url);
            const cacheControl = pathname.startsWith('/assets/') || pathname.startsWith('/chunks/') ? IMMUTABLE_CACHE_CONTROL : REVALIDATE_CACHE_CONTROL;
            return Effect.map(publicFiles, HttpServerResponse.setHeader('Cache-Control', cacheControl));
        };
        return Layer.mergeAll(HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })), HttpRouter.add('GET', '/*', serveStatic));
    }).pipe(Layer.unwrap);

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never>(app: WebApp<E>, routes: (bound: ReturnType<typeof mount.schema<E>>['Type']) => Layer.Layer<A, Err, Served>, options: ServeOptions = {}) => {
    const { assetsRoot, trustedProxies, gracefulShutdownTimeout, renderer: rendererOptions, ...mountOptions } = options;
    const env = ConfigProvider.fromEnv();
    const draining = { value: false };
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : dirname(process.argv[1]), 'assets');
            const indexExists = yield* fs.exists(path.join(root, 'index.html'));
            const readTemplate = indexExists
                ? (templatePath: string) => {
                      const normalized = templatePath === '/' ? 'index.html' : String.replace(/^\/+/u, '')(templatePath);
                      const filePath = path.join(root, normalized);
                      return fs.readFileString(filePath).pipe(Effect.mapError(HostingError.of({ _tag: 'TemplateUnavailable', status: 503 }, `Template ${templatePath}`)));
                  }
                : (templatePath: string) => HostingError.of({ _tag: 'TemplateUnavailable', status: 503 }, `Template ${templatePath}`)();
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    draining.value = true;
                }),
            );
            const mounted = mount(app, runtime, routes, {
                ...mountOptions,
                draining: () => draining.value,
                renderer: { ...rendererOptions, readTemplate },
            });
            return Layer.mergeAll(mounted, staticAssetRoutes(root));
        }),
    );
    const baseMiddleware = Function.flow(HttpMiddleware.xForwardedHeaders({ trustedProxies: trustedProxies ?? DEFAULT_TRUSTED_PROXIES }), HttpMiddleware.decompression(), HttpMiddleware.compression({ algorithms: ['zstd', 'br', 'gzip', 'deflate'] }), HttpMiddleware.baggage);
    const middleware = mountOptions.security === false ? baseMiddleware : Function.flow(baseMiddleware, Security.headers(mountOptions.security));
    const platformServices = Layer.mergeAll(nodeCrypto, layerNodeHttpOptions({ keepAlive: true }), backgroundTasksLayer);
    const telemetry = NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(env.pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(env)))), Layer.provide(fileSystem));
    const serverConfig = layerConfig(
        () => {
            const server = createServer();
            server.keepAliveTimeout = KEEP_ALIVE_TIMEOUT_MS;
            server.headersTimeout = HEADERS_TIMEOUT_MS;
            return server;
        },
        {
            port: Config.Port('PORT'),
            host: Config.option(Config.NonEmptyString('HOST')).pipe(Config.map(Option.getOrUndefined)),
            ...(gracefulShutdownTimeout === undefined ? {} : { gracefulShutdownTimeout: Config.succeed(gracefulShutdownTimeout) }),
        },
    );
    return HttpRouter.serve(application.pipe(HttpRouter.provideRequest(platformServices), Layer.provideMerge(platformServices)), { middleware }).pipe(Layer.provide(serverConfig), Layer.provide(telemetry), Layer.launch);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
