import { resolve } from 'node:path';
import process from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, Function, Predicate, type Record, Schema, SchemaTransformation } from 'effect';
import { CommandLine } from 'effect/process';
import { npmRunPathEnv } from 'npm-run-path';

// --- [TYPES] ---------------------------------------------------------------------------

class ExecutorCommand extends Schema.Opaque<ExecutorCommand>()(Schema.Struct({ command: Schema.NonEmptyArray(Schema.String), cwd: Schema.optionalKey(Schema.String), env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), forwardAllArgs: Schema.optionalKey(Schema.Boolean) })) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), ExecutorCommand]).pipe(Schema.decodeTo(ExecutorCommand, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly run = (stated: ExecutorCommand, options: { readonly root: string; readonly cwd?: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun?: boolean; readonly __unparsed__: readonly string[] }) => {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        const cwd = resolve(options.root, stated.cwd ?? options.cwd ?? '.');
        return options.dryRun === true ? Console.log(`would run: ${CommandLine.display(argv)}`) : Effect.asVoid(run(argv, { cwd, env: npmRunPathEnv({ cwd, env: { ...process.env, ...options.env, ...stated.env } }), stdout: 'inherit', stderr: 'inherit' }));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorCommand };
