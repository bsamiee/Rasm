import { resolve } from 'node:path';
import process from 'node:process';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Duration, Effect, Function, Option, Predicate, type Record, Schema, SchemaTransformation, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';

// --- [TYPES] ---------------------------------------------------------------------------

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(
    Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean), when: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey) }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly parse = Effect.map(
        Effect.promise(() => Promise.all([import('@rasm/shell/syntax/script'), import('@rasm/shell/syntax/dialect'), import('sh-syntax/sync')])),
        ([{ Script }, { Dialect }, { processor }]) => Script.parseCommand(processor, Dialect.of('bash')),
    );
    static readonly resolve = (entry: ExecutorCommand, options: { readonly cwd?: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly __unparsed__: readonly string[] }) => ({
        command: (entry.forwardAllArgs ?? true) ? Array.appendAll(entry.command, options.__unparsed__) : entry.command,
        cwd: entry.cwd ?? options.cwd ?? '.',
        env: { ...options.env, ...entry.env },
        when: entry.when,
    });
    static environment(cwd: string, env: Record.ReadonlyRecord<string, string> = {}) {
        return npmRunPathEnv({ cwd, env: process.env['PATH'] === undefined ? { PATH: '', ...env } : env });
    }
    static readonly run = Effect.fnUntraced(function* (entry: ExecutorCommand, options: Parameters<typeof ExecutorCommand.resolve>[1] & { readonly root: string; readonly dryRun?: boolean }) {
        const resolved = ExecutorCommand.resolve(entry, options);
        const cwd = resolve(options.root, resolved.cwd);
        const spawned = { cwd, env: ExecutorCommand.environment(cwd, resolved.env) };
        const line = CommandLine.display(resolved.command);
        const { planned, allowed } = UndefinedOr.match(entry.when, {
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
        return yield* options.dryRun === true ? Effect.as(Console.log(`would run: ${planned}`), false) : runProcess(resolved.command, { ...spawned, stdout: 'inherit', stderr: 'inherit', forceKillAfter: Duration.infinity }).pipe(Effect.when(allowed), Effect.map(Option.isSome));
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorCommand };
