import { constants, cp, realpath, rm } from 'node:fs/promises';
import { Effect, Function, Option, Path, String } from 'effect';
import { App } from '#/app';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalizePath = (path: Path.Path, target: string): Effect.Effect<string> =>
    Effect.tryPromise({ try: () => realpath(target), catch: Function.constVoid }).pipe(Effect.catch(() => (path.dirname(target) === target ? Effect.succeed(target) : Effect.map(canonicalizePath(path, path.dirname(target)), (parent) => path.join(parent, path.basename(target))))));

const stageAssetTree = Effect.fnUntraced(function* (sourceDir: string, destinationDir: string) {
    const path = yield* Path.Path;
    const unavailable = HostingError.from({ _tag: 'Unavailable' }, destinationDir);
    yield* Effect.all([canonicalizePath(path, path.resolve(sourceDir)), canonicalizePath(path, path.resolve(destinationDir))]).pipe(
        Effect.filterOrFail(
            ([source, destination]) => Option.isNone(path.resolveWithin(source, path.relative(source, destination))) && Option.isNone(path.resolveWithin(destination, path.relative(destination, source))),
            () => HostingError.of({ _tag: 'Invalid' }, destinationDir),
        ),
    );
    yield* Effect.tryPromise({ try: () => rm(destinationDir, { recursive: true, force: true }), catch: unavailable });
    yield* Effect.tryPromise({ try: () => cp(sourceDir, destinationDir, { recursive: true, mode: constants.COPYFILE_FICLONE, filter: (source) => String.toLowerCase(path.extname(source)) !== '.map' && path.basename(source) !== App.workerAssets.headers }), catch: unavailable });
    return destinationDir;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { stageAssetTree };
