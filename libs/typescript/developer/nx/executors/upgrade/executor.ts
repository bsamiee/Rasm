import { Effect, Schema } from 'effect';
import { executor } from '#/executor';

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        commands: Schema.NonEmptyArray(
            Schema.Struct({
                apply: executor.Command.fields.command,
                preview: executor.Command.fields.command.pipe(Schema.optionalKey),
                env: executor.Command.fields.env,
                cwd: executor.Command.fields.cwd,
                forwardAllArgs: executor.Command.fields.forwardAllArgs,
            }),
        ).annotate({
            description: 'Argument lists run in order up to the first failure, a dry run running preview in place of apply or printing apply where no preview is given',
        }),
        cwd: executor.defaulted(Schema.String, '.', 'Folder the commands run in, relative to the workspace root'),
    }).annotate({ description: 'Runs the upgrade commands of a tool' }),
    function* ({ commands, cwd, dryRun, __unparsed__ }, { root }) {
        yield* Effect.forEach(commands, (entry) => executor.Command.run({ ...entry, command: dryRun ? (entry.preview ?? entry.apply) : entry.apply, forwardAllArgs: entry.forwardAllArgs ?? false }, { root, cwd, dryRun: dryRun && entry.preview === undefined, __unparsed__ }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
