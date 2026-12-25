import { join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Effect, Exit, FileSystem, Function, Option, PathFilter, Predicate, Scope } from 'effect';
import { HttpStaticServer } from 'effect/http';
import type { Plugin, ResolvedEnvironmentOptions, Rolldown } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

interface Selection {
    readonly include: readonly (string | PathFilter.Rule)[];
    readonly root?: string | URL | undefined;
    readonly dest?: string | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const selects = Option.liftThrowable((filter: PathFilter.PathFilter, url: string) => !PathFilter.excludes(filter, decodeURIComponent(new URL(url, 'file:').pathname)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const emitFiles = ({
    files,
    consumer = 'client',
    mimeTypes,
}: {
    readonly files: Selection | readonly Selection[] | ((root: string) => Effect.Effect<Selection | readonly Selection[], Error, FileSystem.FileSystem>);
    readonly consumer?: ResolvedEnvironmentOptions['consumer'] | undefined;
    readonly mimeTypes?: Readonly<Record<string, string>> | undefined;
}): Plugin => {
    const select = (project: string) =>
        (Predicate.isFunction(files) ? files(project) : Effect.succeed(files)).pipe(
            Effect.map(Array.ensure),
            Effect.map(Array.map(({ include, root = '.', dest = '' }) => ({ include, dest, root: Predicate.isString(root) ? resolve(project, root) : fileURLToPath(root), filter: PathFilter.select([...include, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]) }))),
        );
    return {
        name: '@rasm/vite/emit-files',
        sharedDuringBuild: true,
        applyToEnvironment: ({ config }) => config.consumer === consumer,
        ...(consumer === 'client' && {
            configureServer({ config, httpServer, middlewares }) {
                const scope = Scope.makeUnsafe();
                httpServer?.once('close', () => {
                    Effect.runFork(Scope.close(scope, Exit.void));
                });
                return Effect.gen(function* () {
                    const { layerHttpServices, makeHandler } = yield* Effect.promise(() => import('@effect/platform-node/NodeHttpServer'));
                    yield* Effect.forEach(
                        yield* select(config.root),
                        ({ root, filter, dest }) =>
                            HttpStaticServer.make({ root, index: undefined, cacheControl: 'no-cache', mimeTypes }).pipe(
                                Effect.flatMap((app) => makeHandler(app, { scope })),
                                Effect.map((handler) => middlewares.use(posix.join(config.base, dest), (request, response, next) => (Option.getOrElse(selects(filter, request.url ?? ''), Function.constFalse) ? handler(request, response) : next()))),
                            ),
                        { discard: true },
                    ).pipe(Effect.provide(layerHttpServices));
                }).pipe(Effect.provide(layer), Effect.runPromise);
            },
        }),
        generateBundle() {
            return Effect.gen({ self: this }, function* () {
                const fs = yield* FileSystem.FileSystem;
                const assets = yield* Effect.forEach(
                    yield* select(this.environment.config.root),
                    ({ include, root, filter, dest }) =>
                        fs.glob(filter, { root }).pipe(
                            Effect.filterOrElse(Array.isReadonlyArrayNonEmpty, () => Effect.sync(() => this.error(`no file under ${root} matches ${include.filter(Predicate.isString).join(', ')}`))),
                            Effect.flatMap(Effect.forEach((file) => fs.readFile(join(root, file)).pipe(Effect.map((source) => ({ type: 'asset', fileName: posix.join(dest, file), originalFileName: join(root, file), source }) satisfies Rolldown.EmittedAsset)), { concurrency: 'unbounded' })),
                        ),
                    { concurrency: 'unbounded' },
                );
                assets.flat().forEach((asset) => {
                    this.addWatchFile(asset.originalFileName);
                    this.emitFile(asset);
                });
            }).pipe(Effect.provide(layer), Effect.runPromise);
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitFiles };
