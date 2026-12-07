import { resolve } from 'node:path';
import { Array, Console, Effect, FileSystem, Schema } from 'effect';
import { Command } from '#/command';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCommands = executor(
    Schema.Struct({
        commands: Schema.Array(Command.Entry)
            .annotate({ description: 'Commands run in order (or concurrently when parallel is true), supporting Nx array spread merging across plugins', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        directories: Schema.Array(Schema.String)
            .annotate({ description: 'Directories created recursively before running commands, relative to the workspace root', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cwd: Schema.String.annotate({ description: 'Default working directory relative to the workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Default environment variables applied to every command' }).pipe(Schema.optionalKey),
        parallel: Schema.Boolean.annotate({ description: 'Runs all commands concurrently when true, or serially up to the first failure when false', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        dryRun: Schema.Boolean.annotate({ description: 'Prints commands without running them, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Runs mergeable command lists with per-command cwd and env',
    }),
    function* ({ commands, directories, parallel, ...options }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        yield* Effect.forEach(Array.dedupe(directories), (dir) => (options.dryRun ? Console.log(`would create: ${dir}`) : fs.makeDirectory(resolve(root, dir), { recursive: true })), { concurrency: 'unbounded', discard: true });
        yield* Effect.forEach(commands, (entry) => Command.run(entry, { ...options, root }), { concurrency: parallel ? 'unbounded' : 1, discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCommands };
