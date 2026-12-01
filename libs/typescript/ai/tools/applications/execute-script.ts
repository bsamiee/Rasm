import { Report } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import type { Act } from '@rasm/macos-automation/act';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Unmatched } from '@rasm/search/unmatched';
import { Context, Effect, Formatter, Option, Predicate, Result, type Schema, Struct, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [SERVICES] ------------------------------------------------------------------------

const Script = Context.Reference<{
    readonly description: string;
    readonly run: (aim: Effect.Success<typeof Target.current>, code: string) => Effect.Effect<{ readonly result: Option.Option<Schema.Json>; readonly written?: typeof Act.Written.Type; readonly released?: Error }, Error, AutomationClient>;
}>('@rasm/application-tools/execute-script/Script', {
    defaultValue: () => ({
        description: "code runs through the script command the target's scripting dictionary declares, and a target declaring none refuses the call with its commands listed",
        run: Effect.fnUntraced(function* ({ row, live }, code) {
            const server = yield* AutomationClient;
            const { script, command } = yield* server.dictionary({ url: row.url });
            yield* Effect.fromOption(script, () => Unmatched.of({ subject: `script command in the dictionary of ${row.name}`, candidates: command.map(Struct.get('name')) }));
            const { reply, written, released } = yield* server.execute({ instance: live.instance, arguments: { direct: code } });
            return { result: Option.some(reply), written, ...(released === undefined ? {} : { released }) };
        }),
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ExecuteScript = {
    Script,
    run: Effect.fnUntraced(function* ({ code }: Tool.Parameters<typeof Tools.execute_script>) {
        const aim = yield* Target.current;
        const [script, { returnEarly }] = yield* Effect.all([Script, ToolCall]);
        yield* returnEarly(yield* Target.ends);
        const { result, written, released } = yield* script.run(aim, code);
        return Report.of({
            result: result.pipe(
                Option.filter(Predicate.isNotNull),
                Option.map((value) => (Predicate.isString(value) ? value : Formatter.format(value))),
                Option.getOrUndefined,
            ),
            written: UndefinedOr.map(written, (read) => Result.match(read, { onFailure: ({ message }) => message, onSuccess: (urls) => urls.map(Format.path) })),
            cleanup: UndefinedOr.map(released, ({ message }) => message),
        });
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecuteScript };
