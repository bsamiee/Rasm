import { resolve } from 'node:path';
import { Array, Console, Effect, FileSystem, Schema } from 'effect';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCommands = executor(
    Schema.Struct({
        commands: executor.defaulted(Schema.Array(executor.Step.Entry), [], 'Commands and executor steps run in order up to the first failure, or concurrently to completion when parallel is true, supporting Nx array spread merging across plugins'),
        directories: executor.defaulted(Schema.Array(Schema.String), [], 'Directories created recursively before running commands, relative to the workspace root'),
        cwd: executor.defaulted(Schema.String, '.', 'Default working directory relative to the workspace root'),
        env: executor.env.annotate({ description: 'Default environment variables applied to every command' }),
        parallel: executor.defaulted(Schema.Boolean, false, 'Runs every entry concurrently and fails with each failure once all finish when true, or serially up to the first failure when false'),
        dryRun: executor.dryRun.annotate({ description: 'Prints commands without running them, default from NX_DRY_RUN' }),
    }).annotate({
        description: 'Runs mergeable lists of commands and executor steps with per-command cwd and env',
    }),
    function* ({ commands, directories, parallel, ...options }, context) {
        const fs = yield* FileSystem.FileSystem;
        const settings = { ...options, root: context.root, context };
        yield* Effect.forEach(Array.dedupe(directories), (dir) => (options.dryRun ? Console.log(`would create: ${dir}`) : fs.makeDirectory(resolve(context.root, dir), { recursive: true })), { concurrency: 'unbounded', discard: true });
        if (!parallel) {
            return yield* Effect.forEach(commands, (entry) => executor.Step.perform(entry, settings), { discard: true });
        }
        const [, failures] = yield* Effect.partition(commands, (entry) => executor.Step.perform(entry, settings), { concurrency: 'unbounded' });
        return Array.isReadonlyArrayNonEmpty(failures) ? yield* Effect.fail(failures) : undefined;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCommands };
