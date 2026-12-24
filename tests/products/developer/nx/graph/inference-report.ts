import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const InferenceReport = Schema.Struct({
    ...Struct.Record(['projects', 'refused'], Schema.Array(Schema.String)),
    entries: Schema.Int,
    stable: Schema.Boolean,
    seconds: Schema.Finite,
    rows: Schema.Array(Schema.Struct({ ...Struct.Record(['kind', 'subject'], Schema.String), changed: Schema.Boolean, again: Schema.Int, stale: Schema.Array(Schema.String) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InferenceReport };
