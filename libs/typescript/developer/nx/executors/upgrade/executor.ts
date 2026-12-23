import { resolve } from 'node:path';
import process from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Schema } from 'effect';
import { ExecutorCommand, ExecutorStep } from '#/command';
import { executor } from '#/executor';

// --- [TYPES] ---------------------------------------------------------------------------

const Move = Schema.Struct({
    apply: ExecutorCommand.fields.command,
    preview: ExecutorCommand.fields.command.pipe(Schema.optionalKey),
    environment: ExecutorCommand.fields.command.pipe(Schema.optionalKey).annotateKey({ description: 'Command run after apply, printing NUL-separated variables the following commands run with' }),
    env: ExecutorCommand.fields.env,
    cwd: ExecutorCommand.fields.cwd,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMove = Schema.is(Move);

const enter = Effect.fnUntraced(function* (command: typeof Move.Type.apply, cwd: string) {
    const { stdout } = yield* run(command, { cwd });
    Object.assign(
        process.env,
        Object.fromEntries(
            Array.map(
                stdout.split('\0').filter((entry) => entry.includes('=')),
                (entry) => [entry.slice(0, entry.indexOf('=')), entry.slice(entry.indexOf('=') + 1)] as const,
            ),
        ),
    );
});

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
                yield* isMove(entry)
                    ? Effect.asVoid(ExecutorCommand.run({ ...entry, command: dryRun ? (entry.preview ?? entry.apply) : entry.apply, forwardAllArgs: false }, { root: context.root, cwd, dryRun: dryRun && entry.preview === undefined, __unparsed__ }))
                    : ExecutorStep.run({ ...entry, forwardAllArgs: false }, { context, dryRun, __unparsed__ });
                yield* dryRun || !isMove(entry) || entry.environment === undefined ? Effect.void : enter(entry.environment, resolve(context.root, entry.cwd ?? cwd));
            }),
            { discard: true },
        );
        yield* Effect.forEach(cacheCommands, (entry) => ExecutorStep.perform({ ...entry, forwardAllArgs: false }, { root: context.root, cwd, context, dryRun, __unparsed__ }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
