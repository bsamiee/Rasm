import { join } from 'node:path';
import { Console, Effect, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                apply: Schema.NonEmptyArray(Schema.String),
                preview: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey),
                env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
            }),
        ).annotate({ description: 'Argument lists run in order up to the first failure, a dry run running preview in place of apply or printing apply where no preview is given' }),
        cwd: Schema.String.annotate({ description: 'Folder the commands run in, relative to the workspace root', default: '.' }),
    }).annotate({ description: 'Runs the upgrade commands of a tool' }),
    function* ({ commands, cwd, dryRun }, { root }) {
        yield* Effect.forEach(
            commands,
            ({ apply, preview, env }) => {
                const argv = dryRun ? preview : apply;
                return argv === undefined ? Console.log(`would run: ${CommandLine.display(apply)}`) : spawn(argv, { cwd: join(root, cwd), env, stdout: 'inherit', stderr: 'inherit' });
            },
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
