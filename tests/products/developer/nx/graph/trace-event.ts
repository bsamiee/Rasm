import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const TraceEvent = Schema.fromJsonString(Schema.Struct({ kind: Schema.String, what: Schema.String, at: Schema.String, owned: Schema.Boolean }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TraceEvent };
