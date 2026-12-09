import { resolve } from 'node:path';
import { Array, Console, Effect, FileSystem, Schema } from 'effect';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCommands = executor(
    Schema.Struct({
        commands: executor.defaulted(Schema.Array(executor.Command.Entry), [], 'Commands run in order (or concurrently when parallel is true), supporting Nx array spread merging across plugins'),
        directories: executor.defaulted(Schema.Array(Schema.String), [], 'Directories created recursively before running commands, relative to the workspace root'),
        cwd: executor.defaulted(Schema.String, '.', 'Default working directory relative to the workspace root'),
        env: executor.env.annotate({ description: 'Default environment variables applied to every command' }),
        parallel: executor.defaulted(Schema.Boolean, false, 'Runs all commands concurrently when true, or serially up to the first failure when false'),
        dryRun: executor.dryRun.annotate({ description: 'Prints commands without running them, default from NX_DRY_RUN' }),
    }).annotate({
        description: 'Runs mergeable command lists with per-command cwd and env',
    }),
    function* ({ commands, directories, parallel, ...options }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        yield* Effect.forEach(Array.dedupe(directories), (dir) => (options.dryRun ? Console.log(`would create: ${dir}`) : fs.makeDirectory(resolve(root, dir), { recursive: true })), { concurrency: 'unbounded', discard: true });
        yield* Effect.forEach(commands, (entry) => executor.Command.run(entry, { ...options, root }), { concurrency: parallel ? 'unbounded' : 1, discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCommands };
