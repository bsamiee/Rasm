import { createServer } from 'node:http';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { layer as fileSystem } from '@effect/platform-node/NodeFileSystem';
import { layerConfig } from '@effect/platform-node/NodeHttpServer';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { Config, ConfigProvider, Effect, Layer, type Record } from 'effect';
import { HttpEffect, HttpMiddleware, HttpRouter, HttpServerResponse, HttpStaticServer, HttpStatus } from 'effect/http';
import { WebApp } from '#/app';
import { mount } from '#/server/mount';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runtime: Parameters<typeof mount>[1] = {
    sqlite: Effect.fnUntraced(function* (variable: string) {
        const { SqliteNode } = yield* Effect.promise(() => import('@rasm/database/sqlite-node'));
        return SqliteNode.layerConfig({ filename: Config.NonEmptyString(variable) }).pipe(Layer.provide(fileSystem));
    }),
    bucket: Effect.fnUntraced(function* (variable: string) {
        const bucket = yield* Config.NonEmptyString(variable);
        const { s3Storage } = yield* Effect.promise(() => import('@rasm/object-storage/s3'));
        return s3Storage(bucket);
    }),
    postgres: Config.Redacted,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const serve = <const E extends Record.ReadonlyRecord<string, WebApp['env'][string]>, A, Err>(app: WebApp<E>, routes: Parameters<typeof mount<E, A, Err>>[2]) => {
    const application = Layer.unwrap(
        Effect.gen(function* () {
            const root = join(process.argv[1] === undefined ? process.cwd() : dirname(process.argv[1]), 'assets');
            const [templateFiles, publicFiles] = yield* Effect.all([HttpStaticServer.make({ root }), HttpStaticServer.make({ root, index: undefined })]);
            return Layer.mergeAll(
                mount(app, runtime, routes, { fetch: HttpEffect.toWebHandler(templateFiles) }),
                HttpRouter.add('GET', WebApp.bundle.readiness, HttpServerResponse.empty()).pipe(Layer.provide(HttpRouter.disableLogger)),
                HttpRouter.add('GET', '/index.html', HttpServerResponse.redirect('/', { status: HttpStatus.fromLiteral('PermanentRedirect') })),
                HttpRouter.add('GET', '/*', publicFiles),
            );
        }),
    );
    const env = ConfigProvider.fromEnv();
    const telemetry = NodeTelemetry.layerFromConfig({ resource: { serviceName: app.name }, target: 'stderr' }).pipe(Layer.provide(ConfigProvider.layer(env.pipe(ConfigProvider.nested(app.name), ConfigProvider.constantCase, ConfigProvider.orElse(env)))), Layer.provide(fileSystem));
    return HttpRouter.serve(application).pipe(Layer.provide([HttpMiddleware.layerTracerDisabledForUrls([WebApp.bundle.readiness]), layerConfig(createServer, { port: Config.Port('PORT') })]), Layer.provide(telemetry), Layer.launch);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serve };
