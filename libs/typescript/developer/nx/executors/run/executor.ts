import { resolve } from 'node:path';
import { Array, Console, Effect, FileSystem, Schema } from 'effect';
import { executor, ExecutorStep } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCommands = executor(
    Schema.Struct({
        commands: executor.defaulted(Schema.Array(ExecutorStep.Entry), [], 'Commands and executor steps run in order or concurrently as parallel states, past a failure as keepGoing states, supporting Nx array spread merging across plugins'),
        directories: executor.defaulted(Schema.Array(Schema.String), [], 'Directories created recursively before running commands, relative to the workspace root'),
        cwd: executor.defaulted(Schema.String, '.', 'Default working directory relative to the workspace root'),
        env: executor.env.annotate({ description: 'Default environment variables applied to every command' }),
        parallel: executor.defaulted(Schema.Boolean, false, 'Runs entries concurrently when true, or in order when false'),
        keepGoing: executor.defaulted(Schema.Boolean, false, 'Runs every entry past a failure and fails with each failure once all finish when true, or stops at the first failure when false'),
        dryRun: executor.dryRun.annotate({ description: 'Prints commands without running them, default from NX_DRY_RUN' }),
    }).annotate({ description: 'Runs mergeable lists of commands and executor steps with per-command cwd and env' }),
    function* ({ commands, directories, parallel, keepGoing, ...options }, context) {
        const fs = yield* FileSystem.FileSystem;
        const perform = (entry: (typeof commands)[number]) => ExecutorStep.perform(entry, { ...options, root: context.root, context });
        yield* Effect.forEach(Array.dedupe(directories), (dir) => (options.dryRun ? Console.log(`would create: ${dir}`) : fs.makeDirectory(resolve(context.root, dir), { recursive: true })), { concurrency: 'unbounded', discard: true });
        const order = { concurrency: parallel ? 'unbounded' : 1, discard: true } as const;
        yield* keepGoing || context.launch?.channels !== undefined ? Effect.validate(commands, perform, order) : Effect.forEach(commands, perform, order);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCommands };
