import { Effect, Schema } from 'effect';
import { ExecutorCommand } from '#/command';
import { executor } from '#/executor';
import { ExecutorStep } from '#/step';

// --- [TYPES] ---------------------------------------------------------------------------

const Move = Schema.Struct({ apply: ExecutorCommand.fields.command, preview: ExecutorCommand.fields.command.pipe(Schema.optionalKey), env: ExecutorCommand.fields.env, cwd: ExecutorCommand.fields.cwd });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMove = Schema.is(Move);

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        commands: Schema.NonEmptyArray(Schema.Union([Move, ExecutorStep])).annotate({ description: 'Argument lists and executor steps of every tool run in order up to the first failure, a dry run running preview in place of apply, printing apply where no preview is given, and passing dryRun to each executor step' }),
        cacheCommands: executor.defaulted(Schema.Array(ExecutorStep.Entry), [], 'Commands and executor steps run once every upgrade command succeeds, removing what the moved versions left stale'),
        cwd: executor.defaulted(Schema.String, '.', 'Folder the commands run in, relative to the workspace root'),
    }).annotate({ description: 'Runs the upgrade commands and executor steps of every tool of a project, then removes what they left stale' }),
    function* ({ commands, cacheCommands, cwd, dryRun, __unparsed__ }, context) {
        yield* Effect.forEach(
            commands,
            Effect.fnUntraced(function* (entry) {
                return yield* isMove(entry)
                    ? Effect.asVoid(ExecutorCommand.run({ ...entry, command: dryRun ? (entry.preview ?? entry.apply) : entry.apply, forwardAllArgs: false }, { root: context.root, cwd, dryRun: dryRun && entry.preview === undefined, __unparsed__ }))
                    : ExecutorStep.run({ ...entry, forwardAllArgs: false }, { context, dryRun, __unparsed__ });
            }),
            { discard: true },
        );
        yield* Effect.forEach(cacheCommands, (entry) => ExecutorStep.perform({ ...entry, forwardAllArgs: false }, { root: context.root, cwd, context, dryRun, __unparsed__ }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
