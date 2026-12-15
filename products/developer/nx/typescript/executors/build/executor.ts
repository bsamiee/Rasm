import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, PathFilter, Schema } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [COMPOSITION] ---------------------------------------------------------------------

const build = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'TypeScript compiler commands run serially from cwd' }),
        stale: executor.defaulted(Schema.Array(Schema.String), [], 'Output and build information globs inside cwd removed before compiling, so deleted sources leave no earlier emit'),
        cwd: executor.cwd,
    }).annotate({ description: 'Removes declared outputs of earlier runs, then runs TypeScript compiler commands' }),
    function* ({ commands, stale, cwd, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const workingDir = resolve(root, cwd);
        yield* Array.match(stale, {
            onEmpty: () => Effect.void,
            onNonEmpty: (patterns) => fs.glob(PathFilter.select(patterns), { root: workingDir }).pipe(Effect.flatMap((files) => Effect.forEach(files, (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true }))),
        });
        yield* Effect.forEach(commands, (command) => run(Array.appendAll(command, __unparsed__), { cwd: workingDir, env: npmRunPathEnv({ cwd: workingDir }), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
