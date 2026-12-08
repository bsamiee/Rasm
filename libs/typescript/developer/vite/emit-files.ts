import { join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Effect, Exit, FileSystem, PathFilter, Scope } from 'effect';
import { HttpStaticServer } from 'effect/http';
import type { Plugin, Rolldown } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const emitFiles = Object.assign(
    Effect.fnUntraced(function* (context: Pick<Rolldown.PluginContext, 'emitFile'>, { root, include, dest = '' }: { readonly root: string; readonly include: Iterable<string | PathFilter.Rule>; readonly dest?: string | undefined }) {
        const fs = yield* FileSystem.FileSystem;
        const files = yield* fs.glob(PathFilter.select([...include, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]), { root });
        const assets = yield* Effect.forEach(files, (file) => fs.readFile(join(root, file)).pipe(Effect.map((source) => ({ type: 'asset', fileName: posix.join(dest, file), originalFileName: join(root, file), source }) satisfies Rolldown.EmittedAsset)), { concurrency: 'unbounded' });
        assets.forEach((asset) => {
            context.emitFile(asset);
        });
        return assets;
    }),
    {
        plugin: ({ root, include, dest, mimeTypes }: { readonly root: URL; readonly include: readonly string[]; readonly dest: string; readonly mimeTypes?: Readonly<Record<string, string>> | undefined }): Plugin => {
            const folder = fileURLToPath(root);
            return {
                name: `@rasm/vite/emit-files:${dest}`,
                sharedDuringBuild: true,
                applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
                configureServer: ({ config: { base }, middlewares, httpServer }) =>
                    Effect.gen(function* () {
                        const { layerHttpServices, makeHandler } = yield* Effect.promise(() => import('@effect/platform-node/NodeHttpServer'));
                        const [scope, services] = yield* Effect.all([Scope.make(), Effect.context<never>()]);
                        httpServer?.once('close', () => {
                            Effect.runForkWith(services)(Scope.close(scope, Exit.void));
                        });
                        const handler = yield* HttpStaticServer.make({ root: folder, index: undefined, cacheControl: 'no-cache', mimeTypes }).pipe(
                            Effect.flatMap((app) => makeHandler(app, { scope })),
                            Effect.provide(layerHttpServices),
                        );
                        middlewares.use(posix.join(base, dest), handler);
                    }).pipe(Effect.runPromise),
                generateBundle() {
                    return emitFiles(this, { root: folder, include, dest }).pipe(Effect.asVoid, Effect.provide(layer), Effect.runPromise);
                },
            };
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitFiles };
