import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const TraceEvent = Schema.fromJsonString(Schema.Struct({ kind: Schema.String, resource: Schema.String, caller: Schema.String, fromPlugin: Schema.Boolean }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TraceEvent };
