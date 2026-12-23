import { Schema, SchemaTransformation, String } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const TAG_LENGTH = 4;
const TAG = /^[\u{21}-\u{7E}]+ *$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Tag = Schema.String.check(Schema.isBetweenLength(1, TAG_LENGTH), Schema.isPattern(TAG)).pipe(Schema.decodeTo(Schema.String.check(Schema.isBetweenLength(TAG_LENGTH, TAG_LENGTH), Schema.isPattern(TAG)), SchemaTransformation.transform({ decode: String.padEnd(TAG_LENGTH), encode: String.trimEnd })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tag };
