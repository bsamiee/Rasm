import { findPackageJSON } from 'node:module';
import { dirname, join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Cause, Effect, FileSystem, PathFilter, Scope, UndefinedOr } from 'effect';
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
        fromPackage: ({ specifier, include, dest, mimeTypes }: { readonly specifier: string; readonly include: readonly string[]; readonly dest: string; readonly mimeTypes?: Readonly<Record<string, string>> | undefined }): Plugin => {
            const resolve = (root: string) => dirname(UndefinedOr.getOrThrowWith(findPackageJSON(specifier, pathToFileURL(join(root, 'package.json'))), () => new Cause.NoSuchElementError(`${specifier} resolves to no package.json from ${root}`)));
            return {
                name: `@rasm/vite/package-files:${specifier}`,
                sharedDuringBuild: true,
                applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
                configureServer: ({ config: { base, root }, middlewares }) =>
                    Effect.gen(function* () {
                        const { layerHttpServices, makeHandler } = yield* Effect.promise(() => import('@effect/platform-node/NodeHttpServer'));
                        const scope = yield* Scope.make();
                        const handler = yield* HttpStaticServer.make({ root: resolve(root), index: undefined, cacheControl: 'no-cache', mimeTypes }).pipe(
                            Effect.flatMap((app) => makeHandler(app, { scope })),
                            Effect.provide(layerHttpServices),
                        );
                        middlewares.use(posix.join(base, dest), handler);
                    }).pipe(Effect.runPromise),
                generateBundle() {
                    return emitFiles(this, { root: resolve(this.environment.config.root), include, dest }).pipe(Effect.asVoid, Effect.provide(layer), Effect.runPromise);
                },
            };
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitFiles };
