import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { Cause, Effect, FileSystem, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { SwiftPackage } from '#/swift-package';

// --- [CONSTANTS] -----------------------------------------------------------------------

const rebuild = CommandLine.display(['nix', 'run', '.#setup', '--', 'nx-swift']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (): string | undefined => UndefinedOr.map(findPackageJSON(import.meta.url), (manifest) => join(dirname(manifest), 'analyzer'));

const binary = (folder: string) => join(SwiftPackage.products(join(folder, '.build'), 'Release'), 'nx-swift-analyzer');

const resolveBinary = Effect.fnUntraced(function* () {
    const folder = yield* Effect.fromNullishOr(locate()).pipe(Effect.mapError(() => new Cause.NoSuchElementError('nx-swift-analyzer absent')));
    const fs = yield* FileSystem.FileSystem;
    yield* fs.access(binary(folder)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`nx-swift-analyzer absent, ${rebuild} builds and stamps it`)));
    return { binary: binary(folder), folder };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign(resolveBinary, { locate, binary, rebuild });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
