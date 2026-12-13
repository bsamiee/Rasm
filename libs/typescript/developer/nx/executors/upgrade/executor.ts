import { Effect, Schema } from 'effect';
import { executor } from '#/executor';

// --- [MODELS] --------------------------------------------------------------------------

class Move extends Schema.Opaque<Move>()(
    Schema.Struct({
        apply: executor.Command.fields.command,
        preview: executor.Command.fields.command.pipe(Schema.optionalKey),
        env: executor.Command.fields.env,
        cwd: executor.Command.fields.cwd,
        forwardAllArgs: executor.Command.fields.forwardAllArgs,
    }),
) {}

const isMove = Schema.is(Move);

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        commands: Schema.NonEmptyArray(Schema.Union([Move, executor.Step])).annotate({
            description: 'Argument lists and executor steps of every tool run in order up to the first failure, a dry run running preview in place of apply, printing apply where no preview is given, and passing dryRun to each executor step',
        }),
        cwd: executor.defaulted(Schema.String, '.', 'Folder the commands run in, relative to the workspace root'),
    }).annotate({ description: 'Runs the upgrade commands and executor steps of every tool of a project' }),
    function* ({ commands, cwd, dryRun, __unparsed__ }, context) {
        yield* Effect.forEach(
            commands,
            (entry) =>
                Effect.gen(function* () {
                    return isMove(entry)
                        ? yield* Effect.asVoid(executor.Command.run({ ...entry, command: dryRun ? (entry.preview ?? entry.apply) : entry.apply, forwardAllArgs: entry.forwardAllArgs ?? false }, { root: context.root, cwd, dryRun: dryRun && entry.preview === undefined, __unparsed__ }))
                        : yield* executor.Step.run({ ...entry, forwardAllArgs: entry.forwardAllArgs ?? false }, { context, dryRun, __unparsed__ });
                }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
