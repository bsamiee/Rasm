import { resolve } from 'node:path';
import process from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, Function, Option, Predicate, type Record, Schema, SchemaTransformation } from 'effect';
import { CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';

// --- [VALUES] --------------------------------------------------------------------------

const FILE_TOKEN = '{args.file}';

// --- [TYPES] ---------------------------------------------------------------------------

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(
    Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean), when: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey) }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    // One command per dependency output for each holding {args.file}, that word taking its absolute path
    static readonly expand = Effect.fnUntraced(function* <E extends object, X, R>(entries: readonly (E | ExecutorCommand)[], { root, files }: { readonly root: string; readonly files: Effect.Effect<readonly string[], X, R> }) {
        const readsFile = (entry: E | ExecutorCommand): entry is ExecutorCommand => 'command' in entry && Array.isArray(entry.command) && entry.command.some((word) => Predicate.isString(word) && word.includes(FILE_TOKEN));
        const held = entries.some(readsFile) ? yield* files : [];
        return entries.flatMap((entry): readonly (typeof entry)[] => (readsFile(entry) ? held.map((file) => ({ ...entry, command: Array.map(entry.command, (word) => word.replaceAll(FILE_TOKEN, resolve(root, file))) })) : [entry]));
    });
    static readonly run = Effect.fnUntraced(function* (stated: ExecutorCommand, options: { readonly root: string; readonly cwd: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        const cwd = resolve(options.root, stated.cwd ?? options.cwd);
        const spawned = { cwd, env: npmRunPathEnv({ cwd, env: { ...process.env, ...options.env, ...stated.env } }) };
        const when = Option.fromUndefinedOr(stated.when);
        yield* options.dryRun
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorCommand };
