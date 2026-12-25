import { resolve } from 'node:path';
import process from 'node:process';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Duration, Effect, Function, Predicate, type Record, Schema, SchemaTransformation, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';

// --- [TYPES] ---------------------------------------------------------------------------

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(
    Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean), when: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey) }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly resolve = (stated: ExecutorCommand, options: { readonly cwd?: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly __unparsed__: readonly string[] }) => ({
        command: (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command,
        cwd: stated.cwd ?? options.cwd ?? '.',
        env: { ...options.env, ...stated.env },
        when: stated.when,
    });
    static readonly run = (stated: ExecutorCommand, options: Parameters<typeof ExecutorCommand.resolve>[1] & { readonly root: string; readonly dryRun?: boolean }) => {
        const { command, cwd: folder, env } = ExecutorCommand.resolve(stated, options);
        const cwd = resolve(options.root, folder);
        const spawned = { cwd, env: npmRunPathEnv({ cwd, env: { ...process.env, ...env } }) };
        const line = CommandLine.display(command);
        const { planned, allowed } = UndefinedOr.match(stated.when, {
            onUndefined: () => ({ planned: line, allowed: Effect.succeed(true) }),
            onDefined: (probe) => {
                const skip = ({ message }: Error) => Effect.as(Console.log(`skipped: ${line}, ${message}`), false);
                return {
                    planned: `${line} when ${CommandLine.display(probe)} succeeds`,
                    allowed: runProcess(probe, spawned).pipe(
                        Effect.as(true),
                        Effect.catchTag('ProcessError', skip),
                        Effect.catchReason('PlatformError', 'NotFound', (_, absent) => skip(absent)),
                    ),
                };
            },
        });
        return options.dryRun === true ? Console.log(`would run: ${planned}`) : runProcess(command, { ...spawned, stdout: 'inherit', stderr: 'inherit', forceKillAfter: Duration.infinity }).pipe(Effect.when(allowed), Effect.asVoid);
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorCommand };
