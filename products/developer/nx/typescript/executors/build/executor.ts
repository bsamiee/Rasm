import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Effect, FileSystem, PathFilter, Schema } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildTypescript = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'TypeScript compiler commands run serially from cwd' }),
        stale: Schema.Array(Schema.String)
            .annotate({ description: 'Relative output globs removed inside cwd before compiling so deleted sources leave no stale artifacts', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cwd: Schema.String.annotate({ description: 'Working directory relative to the workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
    }).annotate({
        description: 'Removes declared stale TypeScript emit globs, then compiles one or more TypeScript programs',
    }),
    function* ({ commands, stale, cwd, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const workingDir = resolve(root, cwd);
        const matched = yield* fs.glob(PathFilter.select(stale), { root: workingDir });
        yield* Effect.forEach(matched, (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true });
        const env = npmRunPathEnv({ cwd: workingDir });
        yield* Effect.forEach(commands, (command) => run(Array.appendAll(command, __unparsed__), { cwd: workingDir, env, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildTypescript };
