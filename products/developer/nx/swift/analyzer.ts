import { findPackageJSON } from 'node:module';
import { dirname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Cause, Effect, FileSystem } from 'effect';
import { CommandLine } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const rebuild = `${CommandLine.display(['mise', 'deps', '--force', 'nx-swift'])} builds and stamps it`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const root = (binary: string) => resolve(dirname(binary), '../../../..');

const resolveBinary = Effect.fnUntraced(function* () {
    const manifest = yield* Effect.fromNullishOr(findPackageJSON(import.meta.url)).pipe(Effect.mapError(() => new Cause.NoSuchElementError('nx-swift-analyzer absent')));
    const binary = fileURLToPath(new URL('analyzer/.build/out/Products/Release/nx-swift-analyzer', pathToFileURL(manifest)));
    const fs = yield* FileSystem.FileSystem;
    yield* fs.access(binary).pipe(Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`nx-swift-analyzer absent, ${rebuild}`)));
    return binary;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign(resolveBinary, { root, rebuild });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
