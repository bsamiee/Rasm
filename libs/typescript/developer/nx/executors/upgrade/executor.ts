import { relative, resolve } from 'node:path';
import process from 'node:process';
import type { ExecutorContext } from '@nx/devkit';
import { getExecutorInformation, parseExecutor } from '@nx/devkit/internal';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Console, Effect, Predicate, Schema, Stream } from 'effect';
import { combineOptionsForExecutor } from 'nx/src/devkit-internals';
import { executor } from '#/executor';
import { ExecutorCommand } from '#/executor-command';

// --- [VALUES] --------------------------------------------------------------------------

const VARIABLE = /^(?<name>[^=]+)=(?<value>.*)$/sv;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Record(Schema.String, Schema.Unknown);
const Step = Schema.Struct({ executor: Schema.NonEmptyString, options: Options.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const Move = Schema.Struct({
    apply: ExecutorCommand.fields.command,
    preview: ExecutorCommand.fields.command.pipe(Schema.optionalKey),
    environment: ExecutorCommand.fields.command.pipe(Schema.optionalKey).annotateKey({ description: 'Command run after apply, printing NUL-separated variables the following commands run with' }),
    env: ExecutorCommand.fields.env,
    cwd: ExecutorCommand.fields.cwd,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStepOptions = Schema.decodeUnknownEffect(Options);
const isMove = Schema.is(Move);

const enter = Effect.fnUntraced(function* (command: typeof Move.Type.apply, cwd: string) {
    const { stdout } = yield* runProcess(command, { cwd });
    Object.assign(process.env, Object.fromEntries(stdout.split('\0').flatMap((entry) => Array.fromNullishOr(VARIABLE.exec(entry)?.groups).map(({ name = '', value = '' }) => [name, value] as const))));
});

const move = Effect.fnUntraced(function* ({ apply, preview, environment, ...entry }: typeof Move.Type, dryRun: boolean, root: string) {
    yield* ExecutorCommand.run({ ...entry, command: dryRun ? (preview ?? apply) : apply }, { root, dryRun: dryRun && preview === undefined, __unparsed__: [] });
    yield* dryRun || environment === undefined ? Effect.void : enter(environment, resolve(root, entry.cwd ?? '.'));
});

const step = Effect.fnUntraced(function* ({ executor: name, options }: typeof Step.Type, dryRun: boolean, context: ExecutorContext) {
    const { implementationFactory, schema } = getExecutorInformation(...parseExecutor(name), context.root, context.projectsConfigurations.projects);
    const stepOptions = yield* decodeStepOptions(combineOptionsForExecutor(dryRun ? { dryRun } : {}, undefined, { options }, schema, context.projectName ?? null, relative(context.root, context.cwd), context.isVerbose));
    const failed = (cause?: unknown) => new Cause.UnknownError(cause, `${name} failed for ${context.projectName ?? context.root}`);
    const outcomes = Effect.try({
        try: () => {
            const produced = implementationFactory()(stepOptions, { ...context, target: { ...context.target, executor: name, options: stepOptions } });
            return Symbol.asyncIterator in produced ? Stream.fromAsyncIterable(produced, failed) : Stream.fromEffect(Effect.tryPromise({ try: () => produced, catch: failed }));
        },
        catch: failed,
    }).pipe(Stream.unwrap, Stream.runCollect);
    yield* dryRun && !Predicate.hasProperty(schema.properties, 'dryRun')
        ? Console.log(`would run: ${name}`)
        : Effect.filterOrFail(
              outcomes,
              Array.every(({ success }) => success),
              () => failed(),
          );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeExecutor = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        commands: Schema.NonEmptyArray(Schema.Union([Move, Step])).annotate({ description: 'Argument lists and executor steps of every tool run in order up to the first failure, a dry run running preview in place of apply, printing apply where no preview is given, and passing dryRun to each executor step' }),
    }).annotate({ description: 'Runs the upgrade commands and executor steps of every tool of a project' }),
    function* ({ commands, dryRun }, context) {
        yield* Effect.forEach(
            commands,
            Effect.fnUntraced(function* (entry) {
                yield* isMove(entry) ? move(entry, dryRun, context.root) : step(entry, dryRun, context);
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeExecutor };
