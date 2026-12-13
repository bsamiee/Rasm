import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Cause, Effect, FileSystem, Option, String } from 'effect';
import { SwiftPackage } from '#/swift-package';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBinary = Effect.fnUntraced(function* () {
    const folder = yield* Effect.fromNullishOr(findPackageJSON(import.meta.url)).pipe(
        Effect.map((manifest) => join(dirname(manifest), 'analyzer')),
        Effect.mapError(() => new Cause.NoSuchElementError('nx-swift-analyzer absent')),
    );
    const fs = yield* FileSystem.FileSystem;
    const editable = yield* fs.exists(join(folder, 'Package.swift'));
    const build = ['swift', 'build', '--package-path', folder, '--configuration', 'release', '--force-resolved-versions', '--no-color-diagnostics', '--disable-index-store'] as const;
    const shipped = join(SwiftPackage.products(join(folder, '.build'), 'Release'), 'nx-swift-analyzer');
    const binary = yield* editable
        ? run(build).pipe(
              Effect.andThen(run([...build, '--show-bin-path'])),
              Effect.map(({ stdout }) => join(String.trim(stdout), 'nx-swift-analyzer')),
          )
        : fs.access(shipped).pipe(
              Effect.as(shipped),
              Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError('nx-swift-analyzer absent')),
          );
    return { binary, source: Option.liftPredicate(folder, () => editable) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign(resolveBinary, { sources: '{Package.swift,Package.resolved,Sources/**/*}' });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
