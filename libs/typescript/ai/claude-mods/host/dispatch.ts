import type { Args, EventResult, Frozen, PaneCloseInput, RenderElement, RenderInput, ToolCallResult, UiPointerInput } from 'claude-code';
import { Context, type Effect } from 'effect';
import type { ModError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class Dispatch extends Context.Service<
    Dispatch,
    {
        readonly draw: (e: Frozen<RenderInput>, proceed: (input: Frozen<RenderInput>) => Effect.Effect<RenderElement, ModError>) => Effect.Effect<RenderElement, ModError>;
        readonly pointer: (e: Frozen<UiPointerInput>) => Effect.Effect<void>;
        readonly closes: (pane: Pick<PaneCloseInput, 'id'>) => Effect.Effect<boolean>;
        readonly compacted: Effect.Effect<void>;
        readonly cleared: Effect.Effect<void>;
        readonly started: (turn: Frozen<Args<'turn.start'>>) => Effect.Effect<void>;
        readonly ended: (turn: Frozen<Args<'turn.complete'>>) => Effect.Effect<unknown>;
        readonly runTool: (e: Frozen<Args<'tool.run'>>, proceed: (input: Frozen<Args<'tool.run'>>) => Effect.Effect<EventResult<'tool.run'>, ModError>) => Effect.Effect<ToolCallResult, ModError>;
        readonly isPrivateAgent: (agent: string) => boolean;
    }
>()('@rasm/claude-mods/host/dispatch') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dispatch };
