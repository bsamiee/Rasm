import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const TraceEvent = Schema.fromJsonString(Schema.Struct({ kind: Schema.String, what: Schema.String, at: Schema.String, owned: Schema.Boolean }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TraceEvent };
