import { dirname, join } from 'node:path';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem } from 'effect';
import type { AfterAllProjectsVersioned } from 'nx/release';
import { runtime } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const updateChangedLocks = Effect.fnUntraced(function* (cwd: string, lockfile: string, argv: Array.NonEmptyReadonlyArray<string>) {
    const fs = yield* FileSystem.FileSystem;
    const found = yield* Effect.tryPromise({
        try: () => globWithWorkspaceContext(cwd, [lockfile, `**/${lockfile}`]),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to locate ${lockfile} files under ${cwd}`),
    });
    const changed = yield* Effect.filter(Array.dedupe(found), (lock) => {
        const absolute = join(cwd, lock);
        return Effect.zipWith(fs.readFileString(absolute), Effect.andThen(run(argv, { cwd: dirname(absolute) }), fs.readFileString(absolute)), (before, after) => before !== after);
    });
    return { changedFiles: [...changed], deletedFiles: Array.empty<string>() };
});

const updateLocks =
    (lockfile: string, argv: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
    (cwd, { dryRun, rootVersionActionsOptions }) =>
        dryRun === true || rootVersionActionsOptions?.['skipLockFileUpdate'] === true ? Promise.resolve({ changedFiles: [], deletedFiles: [] }) : runtime(updateChangedLocks(cwd, lockfile, argv));

// --- [EXPORTS] -------------------------------------------------------------------------

export { updateLocks };
