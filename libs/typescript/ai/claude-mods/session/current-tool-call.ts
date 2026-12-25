import type { Args, Frozen } from 'claude-code';
import { Context, type Effect } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class CurrentToolCall extends Context.Service<CurrentToolCall, Pick<Frozen<Args<'tool.run'>>, 'tool_use_id' | 'agentId'> & { readonly extend: (answer: { readonly context?: readonly string[]; readonly isEnd?: boolean }) => Effect.Effect<void> }>()('@rasm/claude-mods/session/current-tool-call/CurrentToolCall') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurrentToolCall };
