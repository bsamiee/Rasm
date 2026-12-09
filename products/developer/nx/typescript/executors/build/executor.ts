import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, PathFilter, Schema } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [COMPOSITION] ---------------------------------------------------------------------

const build = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'TypeScript compiler commands run serially from cwd' }),
        stale: Schema.Array(Schema.String)
            .annotate({ description: 'Relative output globs removed inside cwd before compiling so deleted sources leave no stale artifacts', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cwd: executor.cwd,
    }).annotate({
        description: 'Removes declared stale TypeScript emit globs, then compiles one or more TypeScript programs',
    }),
    function* ({ commands, stale, cwd, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const workingDir = resolve(root, cwd);
        yield* Effect.forEach(yield* fs.glob(PathFilter.select(stale), { root: workingDir }), (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true });
        yield* Effect.forEach(commands, (command) => run(Array.appendAll(command, __unparsed__), { cwd: workingDir, env: npmRunPathEnv({ cwd: workingDir }), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
