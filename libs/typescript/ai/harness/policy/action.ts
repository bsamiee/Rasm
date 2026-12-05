import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Action = typeof Action.Type;

// --- [MODELS] --------------------------------------------------------------------------

const caller = { call: Schema.String, agent: Schema.Option(Schema.String) };
const Action = Schema.TaggedUnion({
    Shell: { ...caller, command: Schema.String, run: Schema.Literals(['foreground', 'background', 'monitored']) },
    Read: { ...caller, path: Schema.String },
    Write: { ...caller, path: Schema.String, content: Schema.String },
    Edit: { ...caller, path: Schema.String, old: Schema.String, new: Schema.String },
    Fetch: { ...caller, url: Schema.String },
    Mcp: { ...caller, server: Schema.String, tool: Schema.String, input: Schema.Record(Schema.String, Schema.Unknown) },
    Spawn: { ...caller, prompt: Schema.String, model: Schema.Option(Schema.String) },
    Output: { ...caller, tool: Schema.String, text: Schema.String, readOnly: Schema.Boolean },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Action };
