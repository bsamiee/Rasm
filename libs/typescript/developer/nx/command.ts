import { resolve } from 'node:path';
import process from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, Function, Predicate, type Record, Schema, SchemaTransformation, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';

// --- [TYPES] ---------------------------------------------------------------------------

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(
    Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean), when: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey) }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly run = (stated: ExecutorCommand, options: { readonly root: string; readonly cwd?: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun?: boolean; readonly __unparsed__: readonly string[] }) => {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        const cwd = resolve(options.root, stated.cwd ?? options.cwd ?? '.');
        const spawned = { cwd, env: npmRunPathEnv({ cwd, env: { ...process.env, ...options.env, ...stated.env } }) };
        const line = CommandLine.display(argv);
        const { planned, allowed } = UndefinedOr.match(stated.when, {
            onUndefined: () => ({ planned: line, allowed: Effect.succeed(true) }),
            onDefined: (probe) => {
                const skip = ({ message }: Error) => Effect.as(Console.log(`skipped: ${line}, ${message}`), false);
                return {
                    planned: `${line} when ${CommandLine.display(probe)} succeeds`,
                    allowed: run(probe, spawned).pipe(
                        Effect.as(true),
                        Effect.catchTag('ExitError', skip),
                        Effect.catchReason('PlatformError', 'NotFound', (_, absent) => skip(absent)),
                    ),
                };
            },
        });
        return options.dryRun === true ? Console.log(`would run: ${planned}`) : run(argv, { ...spawned, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.when(allowed), Effect.asVoid);
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorCommand };
