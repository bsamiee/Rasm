import { Option, Schema, SchemaTransformation, String } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const trimToNonEmpty = (given: Option.Option<string>) => given.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));

const optionalText = (kept: Schema.Codec<string> = Schema.NonEmptyString) => Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(kept), SchemaTransformation.transformOptional({ decode: trimToNonEmpty, encode: trimToNonEmpty })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { optionalText };
