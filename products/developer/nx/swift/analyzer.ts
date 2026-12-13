import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { Cause, Effect, FileSystem, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const rebuild = CommandLine.display(['nix', 'run', '.#ci-apple-setup', '--', 'nx-swift']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (): string | undefined => UndefinedOr.map(findPackageJSON(import.meta.url), (manifest) => join(dirname(manifest), 'analyzer'));

const resolveBinary = Effect.fnUntraced(function* () {
    const folder = yield* Effect.fromNullishOr(locate()).pipe(Effect.mapError(() => new Cause.NoSuchElementError('nx-swift-analyzer absent')));
    const binary = join(folder, '.build/out/Products/Release/nx-swift-analyzer');
    const fs = yield* FileSystem.FileSystem;
    yield* fs.access(binary).pipe(Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`nx-swift-analyzer absent, ${rebuild} builds and stamps it`)));
    return { binary, folder };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign(resolveBinary, { locate, rebuild });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
