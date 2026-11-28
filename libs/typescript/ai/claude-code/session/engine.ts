import { Context, Data, type Effect, type Option, type Record } from 'effect';
import type { makeEngine, makePlugin } from '#/host/engine';

// --- [TYPES] ---------------------------------------------------------------------------

type Notice = Data.TaggedEnum<{
    Toast: { readonly text: string };
    Notification: { readonly key: string; readonly text: Option.Option<string> };
    Band: { readonly group: string; readonly rows: Record.ReadonlyRecord<string, string> };
    Message: { readonly text: string; readonly agent: Option.Option<string> };
    Note: { readonly text: string; readonly agent: Option.Option<string> };
}>;

// --- [MODELS] --------------------------------------------------------------------------

const Notice = Data.taggedEnum<Notice>();

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine, Effect.Success<ReturnType<typeof makeEngine>>>()('@rasm/claude-code/session/engine') {}
class Plugin extends Context.Service<Plugin, Effect.Success<ReturnType<typeof makePlugin>>>()('@rasm/claude-code/session/engine/Plugin') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Engine, Notice, Plugin };
