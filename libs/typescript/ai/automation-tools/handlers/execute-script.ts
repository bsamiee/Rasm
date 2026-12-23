import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import type { ServerHandle } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Context, Effect, Option, type Scope, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

const Script = Context.Reference<{ readonly description: string; readonly run: (aim: Effect.Success<typeof Target.current>, code: string) => Effect.Effect<Tool.Success<typeof Tools.execute_script>, Error, AutomationClient> }>('@rasm/automation-tools/handlers/execute-script/Script', {
    defaultValue: () => ({
        description: 'code is the direct parameter of the script command in the target dictionary',
        run: Effect.fnUntraced(function* ({ row, live }, code) {
            const server = yield* AutomationClient;
            const { script, command } = yield* server.dictionary({ url: row.url });
            yield* Effect.fromOption(script, () => SearchError.of({ subject: `script command in the dictionary of ${row.name}`, candidates: command.map(Struct.get('name')) }));
            const { reply, written, released } = yield* server.execute({ instance: live.instance, arguments: { direct: code } });
            return { result: Option.some(reply), written, ...(released !== undefined && { released }) };
        }),
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const ExecuteScript = {
    Script,
    run: Effect.fnUntraced(function* ({ code }: Tool.Parameters<typeof Tools.execute_script>): Effect.fn.Return<Tool.Success<typeof Tools.execute_script>, Error, ApplicationCatalog | AutomationClient | ServerHandle | Scope.Scope> {
        const aim = yield* Target.current;
        const [script, { returnEarly }] = yield* Effect.all([Script, ToolCall]);
        yield* returnEarly(yield* Target.ends);
        return yield* script.run(aim, code);
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecuteScript };
