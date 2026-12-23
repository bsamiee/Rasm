import { resolve } from 'node:path';
import { Array, Console, Effect, FileSystem, Schema } from 'effect';
import type { ExecutorCommand } from '#/command';
import { executor } from '#/executor';
import { ExecutorStep } from '#/step';

// --- [VALUES] --------------------------------------------------------------------------

const FILE_TOKEN = '{args.file}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readsFile = (entry: typeof ExecutorStep.Entry.Type): entry is ExecutorCommand => 'command' in entry && entry.command.some((word) => word.includes(FILE_TOKEN));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCommands = executor(
    Schema.Struct({
        commands: executor.defaulted(Schema.Array(ExecutorStep.Entry), [], 'Commands and executor steps run in order or concurrently as parallel states, past a failure as keepGoing states, a command holding {args.file} running once per dependency output the task hashes, as its absolute path'),
        directories: executor.defaulted(Schema.Array(Schema.String), [], 'Directories created recursively before running commands, relative to the workspace root'),
        cwd: executor.defaulted(Schema.String, '.', 'Default working directory relative to the workspace root'),
        env: executor.env.annotate({ description: 'Default environment variables applied to every command' }),
        parallel: executor.defaulted(Schema.Boolean, false, 'Runs entries concurrently when true, or in order when false'),
        keepGoing: executor.defaulted(Schema.Boolean, false, 'Runs every entry past a failure and fails with each failure once all finish when true, or stops at the first failure when false'),
        dryRun: executor.dryRun.annotate({ description: 'Prints commands without running them, default from NX_DRY_RUN' }),
    }).annotate({ description: 'Runs lists of commands and executor steps with per-command cwd and env' }),
    function* ({ commands, directories, parallel, keepGoing, ...options }, context) {
        const fs = yield* FileSystem.FileSystem;
        const perform = (entry: (typeof commands)[number]) => ExecutorStep.perform(entry, { ...options, root: context.root, context });
        yield* Effect.forEach(Array.dedupe(directories), (dir) => (options.dryRun ? Console.log(`would create: ${dir}`) : fs.makeDirectory(resolve(context.root, dir), { recursive: true })), { concurrency: 'unbounded', discard: true });
        const files = commands.some(readsFile) ? yield* context.files : [];
        const entries = commands.flatMap((entry): readonly (typeof entry)[] => (readsFile(entry) ? files.map((file) => ({ ...entry, command: Array.map(entry.command, (word) => word.replaceAll(FILE_TOKEN, resolve(context.root, file))) })) : [entry]));
        const order = { concurrency: parallel ? 'unbounded' : 1, discard: true } as const;
        yield* keepGoing || context.launch.channels !== undefined ? Effect.validate(entries, perform, order) : Effect.forEach(entries, perform, order);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCommands };
