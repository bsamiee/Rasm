import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const InferenceReport = Schema.Struct({
    ...Struct.Record(['refused', 'separated'], Schema.Array(Schema.String)),
    stable: Schema.Boolean,
    rows: Schema.Array(Schema.Struct({ ...Struct.Record(['kind', 'subject'], Schema.String), changesGraph: Schema.Boolean, ...Struct.Record(['stale', 'reverted'], Schema.Array(Schema.String)) })),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InferenceReport };
