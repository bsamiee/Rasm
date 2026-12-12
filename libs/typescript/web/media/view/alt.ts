import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Alt = Schema.TaggedUnion({ Decorative: {}, Described: { text: Schema.NonEmptyString } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Alt };
