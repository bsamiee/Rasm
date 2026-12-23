import { relative, resolve } from 'node:path';
import process from 'node:process';
import type { ExecutorContext } from '@nx/devkit';
import { getExecutorInformation, parseExecutor } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, Function, Option, Predicate, type Record, Schema, SchemaTransformation, Stream } from 'effect';
import { CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';
import { combineOptionsForExecutor } from 'nx/src/devkit-internals';
import { NxError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FILE_TOKEN = '{args.file}';

// --- [TYPES] ---------------------------------------------------------------------------

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(
    Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean), when: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey) }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly expand = Effect.fnUntraced(function* <E extends object, X, R>(entries: readonly (E | ExecutorCommand)[], { root, files }: { readonly root: string; readonly files: Effect.Effect<readonly string[], X, R> }) {
        const readsFile = (entry: E | ExecutorCommand): entry is ExecutorCommand => 'command' in entry && Array.isArray(entry.command) && entry.command.some((word) => Predicate.isString(word) && word.includes(FILE_TOKEN));
        const held = entries.some(readsFile) ? yield* Effect.filterOrFail(files, Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: `a dependency output for ${FILE_TOKEN}` }, root)) : [];
        return entries.flatMap((entry): readonly (typeof entry)[] => (readsFile(entry) ? held.map((file) => ({ ...entry, command: Array.map(entry.command, (word) => word.replaceAll(FILE_TOKEN, resolve(root, file))) })) : [entry]));
    });
    static readonly run = Effect.fnUntraced(function* (stated: ExecutorCommand, options: { readonly root: string; readonly cwd: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun?: boolean; readonly __unparsed__: readonly string[] }) {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        const cwd = resolve(options.root, stated.cwd ?? options.cwd);
        const spawned = { cwd, env: npmRunPathEnv({ cwd, env: { ...process.env, ...options.env, ...stated.env } }) };
        const when = Option.fromUndefinedOr(stated.when);
        yield* options.dryRun === true
            ? Console.log(`would run: ${CommandLine.display(argv)}${Option.match(when, { onNone: () => '', onSome: (probe) => ` when ${CommandLine.display(probe)} succeeds` })}`)
            : Effect.gen(function* () {
                  const allowed = yield* Option.match(when, {
                      onNone: () => Effect.succeed(true),
                      onSome: (probe) =>
                          run(probe, spawned).pipe(
                              Effect.as(true),
                              Effect.catchTag('ExitError', ({ message }) => Effect.as(Console.log(`skipped: ${CommandLine.display(argv)}, ${message}`), false)),
                          ),
                  });
                  yield* Effect.when(run(argv, { ...spawned, stdout: 'inherit', stderr: 'inherit' }), Effect.succeed(allowed));
              });
    });
}

const Options = Schema.Record(Schema.String, Schema.Unknown);

class ExecutorStep extends Schema.Opaque<ExecutorStep>()(Schema.Struct({ executor: Schema.NonEmptyString, options: Options.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), forwardAllArgs: Schema.optionalKey(Schema.Boolean) })) {
    static readonly run = Effect.fnUntraced(function* (stated: ExecutorStep, { context, dryRun = false, __unparsed__ }: { readonly context: ExecutorContext; readonly dryRun?: boolean; readonly __unparsed__: readonly string[] }) {
        const [provider, name] = parseExecutor(stated.executor);
        const { implementationFactory, schema } = getExecutorInformation(provider, name, context.root, context.projectsConfigurations.projects);
        const combined = yield* decodeStepOptions(combineOptionsForExecutor(dryRun ? { dryRun: true } : {}, undefined, { options: stated.options }, schema, context.projectName ?? null, relative(context.root, context.cwd), context.isVerbose));
        const forwarded = (stated.forwardAllArgs ?? true) && Array.isReadonlyArrayNonEmpty(__unparsed__) ? { ...combined, __unparsed__ } : combined;
        const previewed = dryRun && !Predicate.hasProperty(schema.properties, 'dryRun');
        const failed = (cause?: unknown) => new Cause.UnknownError(cause, `${stated.executor} failed for ${context.projectName ?? context.root}`);
        const outcomes = yield* previewed
            ? Effect.as(Console.log(`would run: ${stated.executor}`), [])
            : Effect.try({
                  try: () => {
                      const produced = implementationFactory()(forwarded, { ...context, target: { ...context.target, executor: stated.executor, options: forwarded } });
                      return Symbol.asyncIterator in produced ? Stream.fromAsyncIterable(produced, failed) : Stream.fromEffect(Effect.tryPromise({ try: () => produced, catch: failed }));
                  },
                  catch: failed,
              }).pipe(Stream.unwrap, Stream.runCollect);
        return outcomes.every(({ success }) => success) ? undefined : yield* failed();
    });
    static readonly Entry = Schema.Union([ExecutorCommand.Entry, ExecutorStep]);
    static readonly perform = Effect.fnUntraced(function* (entry: ExecutorCommand | ExecutorStep, options: Parameters<typeof ExecutorCommand.run>[1] & Parameters<typeof ExecutorStep.run>[1]) {
        return yield* isStep(entry) ? ExecutorStep.run(entry, options) : Effect.asVoid(ExecutorCommand.run(entry, options));
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStepOptions = Schema.decodeUnknownEffect(Options);
const isStep = Schema.is(ExecutorStep);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorCommand, ExecutorStep };
