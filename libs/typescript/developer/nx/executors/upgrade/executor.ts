import { resolve } from 'node:path';
import { run } from '@rasm/process/run';
import { Console, Effect, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                apply: Schema.NonEmptyArray(Schema.String),
                preview: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey),
                env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
                cwd: Schema.optionalKey(Schema.String),
            }),
        ).annotate({ description: 'Argument lists run in order up to the first failure, a dry run running preview in place of apply or printing apply where no preview is given' }),
        cwd: Schema.String.annotate({ description: 'Folder the commands run in, relative to the workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
    }).annotate({ description: 'Runs the upgrade commands of a tool' }),
    function* ({ commands, cwd, dryRun }, { root }) {
        yield* Effect.forEach(
            commands,
            ({ apply, preview, env, cwd: entryCwd }) => {
                const argv = dryRun ? preview : apply;
                return argv === undefined ? Console.log(`would run: ${CommandLine.display(apply)}`) : run(argv, { cwd: resolve(root, entryCwd ?? cwd), ...(env !== undefined && { env }), stdout: 'inherit', stderr: 'inherit' });
            },
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
