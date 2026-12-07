import { findPackageJSON } from 'node:module';
import { dirname, join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Cause, Effect, FileSystem, Layer, Scope, Struct, UndefinedOr } from 'effect';
import { HttpStaticServer } from 'effect/http';
import type { Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTORIES = ['cmaps', 'iccs', 'standard_fonts', 'wasm'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolvePdfjsRoot = (root: string): string => dirname(UndefinedOr.getOrThrowWith(findPackageJSON('pdfjs-dist', pathToFileURL(join(root, 'package.json'))) ?? findPackageJSON('pdfjs-dist', import.meta.url), () => new Cause.NoSuchElementError('pdfjs-dist resolves to no package.json')));
const platform = Effect.promise(() => import('@effect/platform-node/NodeHttpServer'));

// --- [COMPOSITION] ---------------------------------------------------------------------

const pdfjs = (): Plugin => ({
    name: '@rasm/media/pdfjs',
    sharedDuringBuild: true,
    applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
    configureServer: ({ config: { base, root }, middlewares }) =>
        Effect.gen(function* () {
            const { layerHttpServices, makeHandler } = yield* platform;
            const scope = yield* Scope.make();
            const folder = resolvePdfjsRoot(root);
            yield* Effect.forEach(
                DIRECTORIES,
                (directory) =>
                    HttpStaticServer.make({ root: join(folder, directory), index: undefined, cacheControl: 'no-cache', mimeTypes: { icc: 'application/vnd.iccprofile' } }).pipe(
                        Effect.flatMap((app) => makeHandler(app, { scope })),
                        Effect.map((handler) => middlewares.use(posix.join(base, 'pdfjs', directory), handler)),
                    ),
                { discard: true },
            ).pipe(Effect.provide(layerHttpServices));
        }).pipe(Effect.runPromise),
    generateBundle() {
        const root = resolvePdfjsRoot(this.environment.config.root);
        return Effect.gen(function* () {
            const fileSystem = yield* FileSystem.FileSystem;
            const fileNames = yield* fileSystem.glob(
                DIRECTORIES.map((directory) => `${directory}/*`),
                { root },
            );
            return yield* Effect.forEach(fileNames, (fileName) => fileSystem.readFile(join(root, fileName)).pipe(Effect.map((source) => ({ fileName: posix.join('pdfjs', fileName), originalFileName: join(root, fileName), source }))), { concurrency: 'unbounded' });
        }).pipe(Effect.provide(platform.pipe(Effect.map(Struct.get('layerHttpServices')), Layer.unwrap)), Effect.flatMap(Effect.forEach((asset) => Effect.sync(() => this.emitFile({ type: 'asset', ...asset })), { discard: true })), Effect.runPromise);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pdfjs };
