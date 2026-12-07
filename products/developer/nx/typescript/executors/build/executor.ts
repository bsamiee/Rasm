import { delimiter, join, resolve } from 'node:path';
import { env } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Effect, FileSystem, type Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const withLocalBins = (workspaceRoot: string, cwd: string): Record.ReadonlyRecord<string, string> => ({
    PATH: [join(cwd, 'node_modules', '.bin'), join(workspaceRoot, 'node_modules', '.bin'), env['PATH'] ?? env['Path'] ?? ''].filter((entry) => entry.length > 0).join(delimiter),
});

const removeStaleOutputs = Effect.fnUntraced(function* (workingDir: string, stale: Array.NonEmptyReadonlyArray<string>) {
    const fs = yield* FileSystem.FileSystem;
    const matched = yield* fs.glob(stale, { root: workingDir }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    yield* Effect.forEach(matched, (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true });
});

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
    function* ({ commands, stale, cwd, __unparsed__: words }, { root }) {
        const workingDir = resolve(root, cwd);
        yield* Array.match(stale, {
            onEmpty: () => Effect.void,
            onNonEmpty: (patterns) => removeStaleOutputs(workingDir, patterns),
        });
        const pathEnv = withLocalBins(root, workingDir);
        yield* Effect.forEach(commands, (command) => run(Array.appendAll(command, words), { cwd: workingDir, env: pathEnv, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildTypescript };
