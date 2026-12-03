import { join } from 'node:path';
import { Console, Effect, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints each move and writes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey),
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                apply: Schema.NonEmptyArray(Schema.String).annotate({ description: "The tool's argument list moving requirements and locks" }),
                preview: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: "The tool's own dry run argument list, run under a dry run in place of apply; absent prints apply and runs nothing" }),
                env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)).annotate({ description: 'Variables this command alone runs with over the inherited environment' }),
            }),
        ).annotate({ description: 'Commands run in order, stopping at the first failure' }),
        cwd: Schema.String.annotate({ description: 'Folder the commands run in, relative to the workspace root', default: '.' }),
    }).annotate({ title: 'Upgrade', description: "Runs a tool's upgrade commands in order, and under a dry run each command's own dry run in its place, printing a command without one" }),
    function* ({ commands, cwd, dryRun }, { root }) {
        yield* Effect.forEach(
            commands,
            ({ apply, preview, env }) => {
                const argv = dryRun ? preview : apply;
                return argv === undefined ? Console.log(`Would run ${CommandLine.display(apply)}`) : spawn(argv, { cwd: join(root, cwd), env, stdout: 'inherit', stderr: 'inherit' });
            },
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
