import { Context, Effect, Option, Record, type Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const Annotations = {
    AlwaysLoad: Context.Reference<boolean>('@rasm/mcp/annotations/AlwaysLoad', { defaultValue: () => false }),
    Instructions: Context.Reference<readonly string[]>('@rasm/mcp/annotations/Instructions', { defaultValue: () => [] }),
    ResultLimit: Context.Reference<number>('@rasm/mcp/annotations/ResultLimit', { defaultValue: () => 500_000 }),
    Visibility: Context.Reference<Effect.Effect<boolean, Error>>('@rasm/mcp/annotations/Visibility', { defaultValue: () => Effect.succeed(true) }),
    meta: (annotations: Context.Context<never>): Record.ReadonlyRecord<string, Schema.Json> =>
        Record.getSomes<string, Schema.Json>({ 'anthropic/maxResultSizeChars': Option.fromUndefinedOr(Context.getOrUndefined(annotations, Annotations.ResultLimit)), 'anthropic/alwaysLoad': Option.fromUndefinedOr(Context.getOrUndefined(annotations, Annotations.AlwaysLoad)) }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Annotations };
