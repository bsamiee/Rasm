import { dirname, join } from 'node:path';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem } from 'effect';
import type { AfterAllProjectsVersioned } from 'nx/release';
import { runtime } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const updateLocks =
    (lockfile: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
    (cwd, { dryRun, rootVersionActionsOptions }) =>
        runtime(
            Effect.gen(function* () {
                if (dryRun === true || rootVersionActionsOptions?.['skipLockFileUpdate'] === true) {
                    return { changedFiles: [], deletedFiles: [] };
                }
                const fs = yield* FileSystem.FileSystem;
                const found = yield* Effect.tryPromise({
                    try: () => globWithWorkspaceContext(cwd, [lockfile, `**/${lockfile}`]),
                    catch: (cause) => new Cause.UnknownError(cause, `Failed to locate ${lockfile} files under ${cwd}`),
                });
                const locks = Array.dedupe(found);
                const changed = yield* Effect.filter(locks, (lock) => {
                    const absolute = join(cwd, lock);
                    return Effect.zipWith(fs.readFileString(absolute), Effect.andThen(run(argv, { cwd: dirname(absolute) }), fs.readFileString(absolute)), (before, after) => before !== after);
                });
                return { changedFiles: [...changed], deletedFiles: [] };
            }),
        );

// --- [EXPORTS] -------------------------------------------------------------------------

export { updateLocks };
