import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import type { ServerHandle } from '@rasm/mcp/server';
import { Effect, type Scope } from 'effect';
import type { Tool } from 'effect/ai';
import type { TargetWatches } from '#/handle/target-watches';
import { Integration } from '#/integration';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const executeScript = Effect.fnUntraced(function* ({ code }: Tool.Parameters<typeof Tools.execute_script>): Effect.fn.Return<Tool.Success<typeof Tools.execute_script>, Error, ApplicationCatalog | AutomationClient | ServerHandle | TargetWatches | Scope.Scope> {
    const [target, { script }, { returnEarly }] = yield* Effect.all([Target.current, Integration, ToolCall]);
    yield* returnEarly(yield* Target.ends);
    return yield* script.run(target, code);
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { executeScript };
