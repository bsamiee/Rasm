import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Alt = Schema.TaggedUnion({ Decorative: {}, Described: { text: Schema.NonEmptyString } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Alt };
