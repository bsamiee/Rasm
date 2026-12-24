import { join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Effect, Exit, FileSystem, Option, PathFilter, Schema, Scope } from 'effect';
import { HttpServerRequest, HttpServerResponse, HttpStaticServer } from 'effect/http';
import type { Plugin, ResolvedEnvironmentOptions, Rolldown } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeCacheControl = Schema.encodeEffect(CacheControl);

const select = (include: Iterable<string | PathFilter.Rule>) => PathFilter.select([...include, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]);

const emitFiles = Object.assign(
    Effect.fnUntraced(function* (context: Pick<Rolldown.PluginContext, 'addWatchFile' | 'emitFile'>, { root, include, dest = '' }: { readonly root: string; readonly include: Iterable<string | PathFilter.Rule>; readonly dest?: string | undefined }) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* fs.glob(select(include), { root });
        const assets = yield* Effect.forEach(files, (file) => fs.readFile(join(root, file)).pipe(Effect.map((source) => ({ type: 'asset', fileName: posix.join(dest, file), originalFileName: join(root, file), source }) satisfies Rolldown.EmittedAsset)), { concurrency: 'unbounded' });
        assets.forEach((asset) => {
            context.addWatchFile(asset.originalFileName);
            context.emitFile(asset);
        });
        return assets;
    }),
    {
        plugin: ({
            root,
            include,
            dest = '',
            mimeTypes,
            consumer = 'client',
        }: {
            readonly root: URL;
            readonly include: readonly (string | PathFilter.Rule)[];
            readonly dest?: string | undefined;
            readonly mimeTypes?: Readonly<Record<string, string>> | undefined;
            readonly consumer?: ResolvedEnvironmentOptions['consumer'] | undefined;
        }): Plugin => {
            const folder = fileURLToPath(root);
            return {
                name: dest === '' ? '@rasm/vite/emit-files' : `@rasm/vite/emit-files:${dest}`,
                sharedDuringBuild: true,
                applyToEnvironment: ({ config }) => config.consumer === consumer,
                ...(consumer === 'client' && {
                    configureServer: ({ config: { base }, middlewares, httpServer }) =>
                        Effect.gen(function* () {
                            const { layerHttpServices, makeHandler } = yield* Effect.promise(() => import('@effect/platform-node/NodeHttpServer'));
                            const [scope, services, fs] = yield* Effect.all([Scope.make(), Effect.context<never>(), FileSystem.FileSystem]);
                            httpServer?.once('close', () => {
                                Effect.runForkWith(services)(Scope.close(scope, Exit.void));
                            });
                            const files = new Set(yield* fs.glob(select(include), { root: folder }));
                            const handler = yield* HttpStaticServer.make({ root: folder, index: undefined, cacheControl: yield* encodeCacheControl({ 'no-cache': true }).pipe(Effect.orDie), mimeTypes }).pipe(
                                Effect.map((app) =>
                                    Effect.flatMap(HttpServerRequest.HttpServerRequest, (request) =>
                                        HttpServerRequest.toURL(request).pipe(
                                            Option.flatMap(({ pathname }) => Option.liftThrowable(decodeURIComponent)(pathname)),
                                            Option.filter((path) => files.has(posix.relative('/', path))),
                                            Option.match({ onNone: () => Effect.succeed(HttpServerResponse.empty({ status: 404 })), onSome: () => app }),
                                        ),
                                    ),
                                ),
                                Effect.flatMap((app) => makeHandler(app, { scope })),
                                Effect.provide(layerHttpServices),
                            );
                            middlewares.use(posix.join(base, dest), handler);
                        }).pipe(Effect.provide(layer), Effect.runPromise),
                }),
                generateBundle() {
                    return emitFiles(this, { root: folder, include, dest }).pipe(Effect.asVoid, Effect.provide(layer), Effect.runPromise);
                },
            };
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitFiles };
