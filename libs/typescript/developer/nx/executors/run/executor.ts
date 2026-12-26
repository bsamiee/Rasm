import { resolve } from 'node:path';
import { Array, Effect, Number, Schema } from 'effect';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { ExecutorCommand } from '#/executor-command';

// --- [VALUES] --------------------------------------------------------------------------

const FILE_TOKEN = '{args.file}';

// --- [COMPOSITION] ---------------------------------------------------------------------

const runExecutor = executor(
    Schema.Struct({
        commands: executor.withDefault(
            Schema.Array(ExecutorCommand.Entry),
            [],
            'Commands run in order or concurrently as parallel states, past a failure as keepGoing states, a command holding {args.file} running once per dependency output the task hashes, as its absolute path, and {args.workers} expanding to the bounded worker count of the task',
        ),
        cwd: executor.withDefault(Schema.String, '.', 'Default working directory relative to the workspace root'),
        env: executor.env.annotate({ description: 'Default environment variables applied to every command' }),
        parallel: executor.withDefault(Schema.Boolean, false, 'Runs entries concurrently when true, or in order when false'),
        keepGoing: executor.withDefault(Schema.Boolean, false, 'Runs every entry past a failure and fails with each failure once all finish when true, or stops at the first failure when false'),
    }).annotate({ description: 'Runs lists of commands with per-command cwd and env' }),
    function* ({ commands, parallel, keepGoing, ...options }, { files, host, launch, parallel: maxParallel, project, root, targetName }) {
        const readsFile = ({ command }: ExecutorCommand) => command.some((word) => word.includes(FILE_TOKEN));
        const read = commands.some(readsFile) ? yield* Effect.filterOrFail(files, Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `a dependency output for ${FILE_TOKEN}` }, root)) : [];
        const workers = `${Number.min(maxParallel, (targetName === undefined ? undefined : project.data.targets?.[targetName]?.weight) ?? maxParallel)}`;
        const substitute = (command: ExecutorCommand['command'], file?: string) => Array.map(command, (word) => (file === undefined ? word : word.replaceAll(FILE_TOKEN, resolve(root, file))).replaceAll('{args.workers}', workers));
        const entries = commands.flatMap((entry) => (readsFile(entry) ? read.map((file) => ({ ...entry, command: substitute(entry.command, file) })) : [{ ...entry, command: substitute(entry.command) }]));
        const perform = (entry: ExecutorCommand) => host(ExecutorCommand.run(entry, { ...options, root }), Effect.succeed(ExecutorCommand.resolve(entry, options)));
        const order = { concurrency: parallel ? 'unbounded' : 1, discard: true } as const;
        yield* keepGoing || launch.channels !== undefined ? Effect.validate(entries, perform, order) : Effect.forEach(entries, perform, order);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runExecutor };
