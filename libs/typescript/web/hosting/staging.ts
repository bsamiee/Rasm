import { cp, realpath, rm } from 'node:fs/promises';
import { Effect, Function, Option, Path, String } from 'effect';
import { HostingError } from '#/error';

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonicalizePath = (path: Path.Path, target: string, trailing: readonly string[] = []): Effect.Effect<string> =>
    Effect.gen(function* () {
        const current = path.resolve(target);
        const resolved = yield* Effect.tryPromise({ try: () => realpath(current), catch: Function.constVoid }).pipe(Effect.option);
        if (Option.isSome(resolved)) {
            return trailing.length === 0 ? resolved.value : path.join(resolved.value, ...trailing.toReversed());
        }
        const parent = path.dirname(current);
        if (parent === current) {
            return trailing.length === 0 ? current : path.join(current, ...trailing.toReversed());
        }
        return yield* canonicalizePath(path, parent, [...trailing, path.basename(current)]);
    });

const pathsOverlap = (path: Path.Path, a: string, b: string): boolean => Option.isSome(path.resolveWithin(a, path.relative(a, b))) || Option.isSome(path.resolveWithin(b, path.relative(b, a)));

const stageAssetTree = Effect.fnUntraced(function* (sourceDir: string, destinationDir: string) {
    const path = yield* Path.Path;
    const failed = HostingError.of({ _tag: 'AssetStagingFailed' }, destinationDir);
    const [canonicalSource, canonicalDestination] = yield* Effect.all([canonicalizePath(path, sourceDir), canonicalizePath(path, destinationDir)]);
    if (pathsOverlap(path, canonicalSource, canonicalDestination)) {
        return yield* failed();
    }
    yield* Effect.tryPromise({ try: () => rm(destinationDir, { recursive: true, force: true }), catch: failed });
    yield* Effect.tryPromise({
        try: () => cp(sourceDir, destinationDir, { recursive: true, force: true, filter: (source) => String.toLowerCase(path.extname(source)) !== '.map' }),
        catch: failed,
    });
    return destinationDir;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { stageAssetTree };
