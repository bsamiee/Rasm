import { resolve } from 'node:path';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Predicate, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';

// --- [MODELS] --------------------------------------------------------------------------

const CommandEntry = Schema.Union([
    Schema.NonEmptyArray(Schema.String),
    Schema.Struct({
        command: Schema.NonEmptyArray(Schema.String),
        cwd: Schema.optionalKey(Schema.String),
        env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        forwardAllArgs: Schema.optionalKey(Schema.Boolean),
    }),
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const runCommands = executor(
    Schema.Struct({
        commands: Schema.Array(CommandEntry)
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
    function* ({ commands, directories, cwd, env, parallel, dryRun, __unparsed__: words }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        yield* Effect.forEach(Array.dedupe(directories), (dir) => (dryRun ? Console.log(`would create: ${dir}`) : fs.makeDirectory(resolve(root, dir), { recursive: true })), { concurrency: 'unbounded', discard: true });
        yield* Effect.forEach(
            commands,
            (entry) => {
                const { command, cwd: entryCwd = cwd, env: entryEnv, forwardAllArgs = true } = Predicate.hasProperty(entry, 'command') ? entry : { command: entry, cwd, env: undefined, forwardAllArgs: true };
                const mergedEnv = env !== undefined || entryEnv !== undefined ? { ...env, ...entryEnv } : undefined;
                const argv = forwardAllArgs ? Array.appendAll(command, words) : command;
                return dryRun ? Console.log(`would run: ${CommandLine.display(argv)}`) : run(argv, { cwd: resolve(root, entryCwd), ...(mergedEnv !== undefined && { env: mergedEnv }), stdout: 'inherit', stderr: 'inherit' });
            },
            { concurrency: parallel ? 'unbounded' : 1, discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runCommands };
