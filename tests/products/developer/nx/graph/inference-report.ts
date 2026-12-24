import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const InferenceReport = Schema.Struct({
    ...Struct.Record(['projects', 'refused'], Schema.Array(Schema.String)),
    entries: Schema.Int,
    stable: Schema.Boolean,
    seconds: Schema.Finite,
    rows: Schema.Array(Schema.Struct({ ...Struct.Record(['kind', 'subject'], Schema.String), again: Schema.Int, ...Struct.Record(['decisions', 'forced', 'stale', 'back'], Schema.Array(Schema.String)) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InferenceReport };
