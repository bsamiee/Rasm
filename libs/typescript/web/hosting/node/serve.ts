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
import type { Renderer } from '#/html/renderer';
import { mount } from '#/http/mount';

// --- [TYPES] ---------------------------------------------------------------------------

type MountRuntime = Parameters<typeof mount>[1];
type MountBound<E extends Record.ReadonlyRecord<string, WebApp['env'][string]>> = ReturnType<typeof mount.schema<E>>['Type'];
type MountServed<Extra = never> = Layer.Services<ReturnType<Parameters<typeof mount<Record.ReadonlyRecord<string, WebApp['env'][string]>>>[2]>> | Extra | HttpRouter.Request.From<'Requires', Extra>;
type BaseMountOptions = Omit<NonNullable<Parameters<typeof mount>[3]>, 'draining' | 'readiness'>;

interface ServeOptions<ReadinessErr = never> extends BaseMountOptions {
    readonly readiness?: Effect.Effect<void, ReadinessErr>;
    readonly assetsRoot?: string;
    readonly trustedProxies?: Parameters<typeof HttpMiddleware.xForwardedHeaders>[0]['trustedProxies'];
    readonly gracefulShutdownTimeout?: Duration.Input;
    readonly worker?: {
        readonly disableLogger?: boolean;
        readonly passThroughOnException?: boolean;
        readonly flushTimeout?: Duration.Input;
    };
}

interface ServeHtmlOptions<ReadinessErr = never> extends ServeOptions<ReadinessErr> {
    readonly renderer?: Parameters<typeof Renderer.fromFileSystem>[1];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePathname = Option.liftThrowable(decodeURIComponent);
const isFile = ({ type }: FileSystem.File.Info): boolean => type === 'File';
const buildStaticMiddleware = Effect.fnUntraced(function* (root: string, fs: FileSystem.FileSystem, path: Path.Path) {
    const [immutableFiles, revalidatedFiles] = yield* Effect.all([HttpStaticServer.make({ root, index: undefined, cacheControl: `public, max-age=${Duration.toSeconds(Duration.days(365))}, immutable` }), HttpStaticServer.make({ root, index: undefined, cacheControl: 'public, max-age=0, must-revalidate' })]);
    const resolveRelative = (request: HttpServerRequest.HttpServerRequest) =>
        HttpServerRequest.toURL(request).pipe(
            Option.map(Struct.get('pathname')),
            Option.flatMap(decodePathname),
            Option.filter((decoded) => !decoded.includes('\0')),
            Option.flatMap((decoded) => path.resolveWithin(root, String.replace(/^\/+/u, '')(decoded))),
            Option.map((resolved) => path.relative(root, resolved)),
            Option.filter(String.isNonEmpty),
        );
    return HttpRouter.middleware(
        (effect) =>
            Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                if (request.method !== 'GET' && request.method !== 'HEAD') {
                    return yield* effect;
                }
                const relative = Option.getOrUndefined(resolveRelative(request));
                if (relative === undefined) {
                    return yield* effect;
                }
                if (relative === 'index.html') {
                    return HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') });
                }
                if (String.toLowerCase(path.extname(relative)) === '.map' || relative.split(path.sep).some(String.startsWith('.'))) {
                    return yield* effect;
                }
                if (!Option.exists(yield* Effect.option(fs.stat(path.join(root, relative))), isFile)) {
                    return yield* effect;
                }
                const target = relative.startsWith(`${WebApp.bundle.assets}${path.sep}`) || relative.startsWith(`${WebApp.bundle.chunks}${path.sep}`) ? immutableFiles : revalidatedFiles;
                const canonicalUrl = `/${relative.split(path.sep).map(encodeURIComponent).join('/')}`;
                return yield* Effect.provideService(target, HttpServerRequest.HttpServerRequest, request.modify({ url: canonicalUrl }));
            }),
        { global: true },
    );
});

const loadRendererLayer = (root: string, rendererOptions?: Parameters<typeof Renderer.fromFileSystem>[1]) =>
    Effect.map(
        Effect.promise(() => import('#/html/renderer')),
        ({ Renderer: HtmlRenderer }) => HtmlRenderer.fromFileSystem(root, rendererOptions),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime: MountRuntime = {
    sqlite: (variable) =>
        Effect.map(
            Effect.promise(() => import('@rasm/database/sqlite-node')),
            ({ SqliteNode }) => SqliteNode.layerConfig({ filename: Config.NonEmptyString(variable) }).pipe(Layer.provide(fileSystem)),
        ),
    bucket: Effect.fnUntraced(function* (variable: string) {
        const bucket = yield* Config.NonEmptyString(variable);
        const { S3 } = yield* Effect.promise(() => import('@rasm/object-storage/s3'));
        return S3.env(bucket);
    }),
    postgres: Config.Redacted,
};

const serveWith = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A, Err, RExtra, RIn extends MountServed<RExtra>, ReadinessErr>(
    app: WebApp<E>,
    routes: (bound: MountBound<E>) => Layer.Layer<A, Err, RIn>,
    extraLayer: (root: string) => Effect.Effect<Layer.Layer<RExtra, never, FileSystem.FileSystem | Path.Path>>,
    options: ServeOptions<ReadinessErr>,
) => {
    const { assetsRoot, trustedProxies, gracefulShutdownTimeout, worker: _worker, ...mountOptions } = options;
    const draining = { value: false };
    const shutdownTimeout = gracefulShutdownTimeout ?? Duration.seconds(20);
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const fibers = yield* FiberSet.make<unknown, never>();
            const backgroundTasksLayer = Layer.succeed(mount.BackgroundTasks, {
                waitUntil: (effect) => FiberSet.run(fibers, effect.pipe(Effect.scoped, Effect.ignore({ log: 'Error' }))).pipe(Effect.asVoid),
            });
            const root = path.resolve(assetsRoot ?? path.join(process.argv[1] === undefined ? process.cwd() : path.dirname(process.argv[1]), WebApp.bundle.assets));
            const appServices = Layer.mergeAll(yield* extraLayer(root), backgroundTasksLayer);
            const mounted = mount(app, runtime, routes, { ...mountOptions, draining: () => draining.value }).pipe(HttpRouter.provideRequest(appServices), Layer.provide(appServices));
            const drainBackgroundTasks = () => Effect.addFinalizer(() => FiberSet.awaitEmpty(fibers).pipe(Effect.timeoutOption(shutdownTimeout), Effect.asVoid));
            return (yield* fs.exists(root)) ? mounted.pipe(Layer.provideMerge(yield* buildStaticMiddleware(root, fs, path)), Layer.tap(drainBackgroundTasks)) : Layer.tap(mounted, drainBackgroundTasks);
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
    const platformServices = Layer.mergeAll(nodeCrypto, layerNodeHttpOptions({ keepAlive: true }));
    const env = ConfigProvider.fromEnv();
    const telemetry = NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(env.pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(env)))));
    const serverConfig = layerConfig(createServer, {
        port: Config.Port('PORT'),
        host: Config.NonEmptyString('HOST').pipe(Config.withDefault(undefined)),
        gracefulShutdownTimeout: Config.succeed(gracefulShutdownTimeout),
    });
    const markDraining = () =>
        Effect.addFinalizer(() =>
            Effect.sync(() => {
                draining.value = true;
            }),
        );
    return HttpRouter.serve(application.pipe(HttpRouter.provideRequest(platformServices), Layer.provide(platformServices)), { middleware }).pipe(Layer.tap(markDraining), Layer.provide(serverConfig), Layer.provide(telemetry), Layer.launch);
};

const serveApp = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, RIn extends MountServed = MountServed, ReadinessErr = never>(app: WebApp<E>, routes: (bound: MountBound<E>) => Layer.Layer<A, Err, RIn>, options: ServeOptions<ReadinessErr> = {}) =>
    serveWith(app, routes, () => Effect.succeed(Layer.empty), options);

const serveHtml = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A = never, Err = never, RIn extends MountServed<Renderer> = MountServed<Renderer>, ReadinessErr = never>(app: WebApp<E>, routes: (bound: MountBound<E>) => Layer.Layer<A, Err, RIn>, options: ServeHtmlOptions<ReadinessErr> = {}) => {
    const { renderer, ...baseOptions } = options;
    return serveWith(app, routes, (root) => loadRendererLayer(root, renderer), baseOptions);
};

const serve = Object.assign(serveApp, { html: serveHtml });

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
