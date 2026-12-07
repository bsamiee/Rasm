import { Effect, Schema } from 'effect';
import { Command } from '#/command';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        commands: Schema.NonEmptyArray(Schema.Struct({ apply: Command.fields.command, preview: Command.fields.command.pipe(Schema.optionalKey), env: Command.fields.env, cwd: Command.fields.cwd })).annotate({
            description: 'Argument lists run in order up to the first failure, a dry run running preview in place of apply or printing apply where no preview is given',
        }),
        cwd: Schema.String.annotate({ description: 'Folder the commands run in, relative to the workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
    }).annotate({ description: 'Runs the upgrade commands of a tool' }),
    function* ({ commands, cwd, dryRun }, { root }) {
        yield* Effect.forEach(commands, (entry) => Command.run({ ...entry, command: dryRun ? (entry.preview ?? entry.apply) : entry.apply, forwardAllArgs: false }, { root, cwd, dryRun: dryRun && entry.preview === undefined, __unparsed__: [] }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
