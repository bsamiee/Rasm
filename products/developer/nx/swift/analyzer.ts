import { globSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';
import { hashFile, hashObject, PluginCache } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Cause, Effect, FileSystem, Option } from 'effect';
import { SwiftPackage } from '#/swift-package';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCES = '{Package.swift,Package.resolved,Sources/**/*}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBinary = Effect.fnUntraced(function* () {
    const folder = yield* Effect.fromNullishOr(findPackageJSON(import.meta.url)).pipe(
        Effect.mapBoth({ onSuccess: (manifest) => join(dirname(manifest), 'analyzer'), onFailure: () => new Cause.NoSuchElementError('nx-swift-analyzer absent') }),
    );
    const fs = yield* FileSystem.FileSystem;
    const binary = join(SwiftPackage.products(join(folder, '.build'), 'Release'), 'nx-swift-analyzer');
    const editable = yield* fs.exists(join(folder, 'Package.swift'));
    yield* editable
        ? Effect.gen(function* () {
              const { stamp: toolchain } = yield* SwiftPackage.toolchain;
              const cache = new PluginCache<string>(NxWorkspace.dataDirectory(workspaceRoot, 'rasm-nx-swift-analyzer.hash'));
              const stamp = hashObject([
                  toolchain,
                  ...globSync(SOURCES, { cwd: folder, withFileTypes: true })
                      .filter((entry) => entry.isFile())
                      .map((entry) => join(entry.parentPath, entry.name))
                      .toSorted()
                      .map((at) => [at, hashFile(at)]),
              ]);
              const current = cache.get(folder) === stamp && (yield* fs.exists(binary));
              yield* current
                  ? Effect.void
                  : run(['swift', 'build', '--package-path', folder, '--configuration', 'release', '--force-resolved-versions', '--no-color-diagnostics', '--disable-index-store']).pipe(
                        Effect.andThen(
                            Effect.sync(() => {
                                cache.set(folder, stamp);
                                cache.writeToDisk();
                            }),
                        ),
                    );
          })
        : fs.access(binary).pipe(Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError('nx-swift-analyzer absent')));
    return { binary, source: editable ? Option.some(folder) : Option.none<string>() };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign(resolveBinary, { sources: SOURCES });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
