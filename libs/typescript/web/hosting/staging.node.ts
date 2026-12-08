import { cp, realpath, rm } from 'node:fs/promises';
import { Effect, Function, Option, Path, String } from 'effect';
import { WebApp } from '#/app';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalizePath = (path: Path.Path, target: string): Effect.Effect<string> =>
    Effect.tryPromise({ try: () => realpath(target), catch: Function.constVoid }).pipe(Effect.catch(() => (path.dirname(target) === target ? Effect.succeed(target) : Effect.map(canonicalizePath(path, path.dirname(target)), (parent) => path.join(parent, path.basename(target))))));

const stageAssetTree = Effect.fnUntraced(function* (sourceDir: string, destinationDir: string) {
    const path = yield* Path.Path;
    const failed = HostingError.of({ _tag: 'Failed' }, destinationDir);
    yield* Effect.all([canonicalizePath(path, path.resolve(sourceDir)), canonicalizePath(path, path.resolve(destinationDir))]).pipe(
        Effect.filterOrFail(
            ([source, destination]) => Option.isNone(path.resolveWithin(source, path.relative(source, destination))) && Option.isNone(path.resolveWithin(destination, path.relative(destination, source))),
            () => failed(),
        ),
    );
    yield* Effect.tryPromise({ try: () => rm(destinationDir, { recursive: true, force: true }), catch: failed });
    yield* Effect.tryPromise({
        try: () => cp(sourceDir, destinationDir, { recursive: true, force: true, filter: (source) => String.toLowerCase(path.extname(source)) !== '.map' && path.basename(source) !== WebApp.workerAssets.headers }),
        catch: failed,
    });
    return destinationDir;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { stageAssetTree };
