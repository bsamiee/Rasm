import { resolve } from 'node:path';
import { run } from '@rasm/process/run';
import { Array, Console, Function, Predicate, type Record, Schema, SchemaTransformation } from 'effect';
import { CommandLine } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

class Command extends Schema.Opaque<Command>()(
    Schema.Struct({
        command: Schema.NonEmptyArray(Schema.String),
        cwd: Schema.optionalKey(Schema.String),
        env: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        forwardAllArgs: Schema.optionalKey(Schema.Boolean),
    }),
) {
    static readonly Entry = Schema.Union([Schema.NonEmptyArray(Schema.String), Command]).pipe(Schema.decodeTo(Command, SchemaTransformation.transform({ decode: (entry) => (Predicate.hasProperty(entry, 'command') ? entry : { command: entry }), encode: Function.identity })));
    static readonly run = (stated: Command, options: { readonly root: string; readonly cwd: string; readonly env?: Record.ReadonlyRecord<string, string> | undefined; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) => {
        const argv = (stated.forwardAllArgs ?? true) ? Array.appendAll(stated.command, options.__unparsed__) : stated.command;
        return options.dryRun ? Console.log(`would run: ${CommandLine.display(argv)}`) : run(argv, { cwd: resolve(options.root, stated.cwd ?? options.cwd), env: { ...options.env, ...stated.env }, stdout: 'inherit', stderr: 'inherit' });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Command };
