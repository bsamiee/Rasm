import { dirname, join } from 'node:path';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem } from 'effect';
import type { AfterAllProjectsVersioned } from 'nx/release';
import { NxRuntime } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const updateLocks =
    (lockfile: string, command: Array.NonEmptyReadonlyArray<string>): AfterAllProjectsVersioned =>
    (root, { dryRun, rootVersionActionsOptions }) =>
        dryRun === true || rootVersionActionsOptions?.['skipLockFileUpdate'] === true
            ? Promise.resolve({ changedFiles: [], deletedFiles: [] })
            : NxRuntime(
                  Effect.gen(function* () {
                      const fs = yield* FileSystem.FileSystem;
                      const locks = yield* Effect.promise(() => globWithWorkspaceContext(root, [lockfile, `**/${lockfile}`]));
                      const changedFiles = yield* Effect.filter(Array.dedupe(locks), (lock) => {
                          const file = join(root, lock);
                          const text = fs.readFileString(file);
                          return Effect.zipWith(text, Effect.andThen(runProcess(command, { cwd: dirname(file) }), text), (before, after) => before !== after);
                      });
                      return { changedFiles, deletedFiles: [] };
                  }),
              );

// --- [EXPORTS] -------------------------------------------------------------------------

export { updateLocks };
