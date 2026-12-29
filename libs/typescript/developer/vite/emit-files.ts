import { join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Cause, Effect, FileSystem, flow, Formatter, Function, Option, PathFilter, Predicate, Scope } from 'effect';
import type { Plugin, ResolvedEnvironmentOptions } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

interface Selection {
    readonly include: readonly (string | PathFilter.Rule)[];
    readonly root?: string | URL | undefined;
    readonly dest?: string | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isServed = flow(
    Option.liftThrowable((filter: PathFilter.PathFilter, url: string) => {
        const { pathname, searchParams } = new URL(url, 'file:');
        return !(searchParams.has('import') || PathFilter.excludes(filter, decodeURIComponent(pathname)));
    }),
    Option.getOrElse(Function.constFalse),
);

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
        Effect.map(
            Predicate.isFunction(files) ? files(project) : Effect.succeed(files),
            flow(
                Array.ensure,
                Array.map(({ include, root = '.', dest = '' }) => ({ include, dest, root: Predicate.isString(root) ? resolve(project, root) : fileURLToPath(root), filter: PathFilter.select([...include, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]) })),
            ),
        );
    return {
        name: 'vite/emit-files',
        sharedDuringBuild: true,
        applyToEnvironment: ({ config }) => config.consumer === consumer,
        ...(consumer === 'client' && {
            configureServer: ({ config, middlewares }) =>
                Effect.gen(function* () {
                    const [{ layerHttpServices, makeHandler }, { HttpStaticServer }] = yield* Effect.promise(() => Promise.all([import('@effect/platform-node/NodeHttpServer'), import('effect/http')]));
                    const scope = yield* Scope.make();
                    const selections = yield* select(config.root);
                    yield* Effect.forEach(
                        selections,
                        ({ root, filter, dest }) =>
                            HttpStaticServer.make({ root, index: undefined, cacheControl: 'no-cache', mimeTypes }).pipe(
                                Effect.flatMap((app) => makeHandler(app, { scope })),
                                Effect.map((handler) => middlewares.use(posix.join(config.base, dest), (request, response, next) => (isServed(filter, request.url ?? '') ? handler(request, response) : next()))),
                            ),
                        { discard: true },
                    ).pipe(Effect.provide(layerHttpServices));
                    const folders = selections.filter(({ dest }) => dest !== '').map(({ dest }) => posix.join(config.base, dest, '/'));
                    return () => {
                        middlewares.use(({ url, originalUrl = '' }, response, next) => {
                            const answer = url === '/index.html' && folders.some((folder) => originalUrl.startsWith(folder)) ? () => response.writeHead(404).end() : next;
                            answer();
                        });
                    };
                }).pipe(Effect.provide(layer), Effect.runPromise),
        }),
        generateBundle() {
            return Effect.gen({ self: this }, function* () {
                const fs = yield* FileSystem.FileSystem;
                const assets = yield* Effect.forEach(
                    yield* select(this.environment.config.root),
                    Effect.fnUntraced(function* ({ include, root, filter, dest }) {
                        const matches = yield* fs.glob(filter, { root });
                        const unmatched = include.filter((rule) => {
                            const alone = PathFilter.select([rule]);
                            return alone.rules.some(({ _tag }) => _tag === 'Include') && matches.every((file) => PathFilter.excludes(alone, file));
                        });
                        yield* Array.isArrayNonEmpty(unmatched) ? new Cause.NoSuchElementError(`no file under ${root} matches ${Formatter.format(unmatched)}`) : Effect.void;
                        return yield* Effect.forEach(
                            matches,
                            (file) => {
                                const originalFileName = join(root, file);
                                return Effect.map(fs.readFile(originalFileName), (source) => ({ fileName: posix.join(dest, file), originalFileName, source }));
                            },
                            { concurrency: 'unbounded' },
                        );
                    }),
                    { concurrency: 'unbounded' },
                );
                assets.flat().forEach((asset) => {
                    this.addWatchFile(asset.originalFileName);
                    this.emitFile({ type: 'asset', ...asset });
                });
            }).pipe(Effect.provide(layer), Effect.runPromise);
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitFiles };
