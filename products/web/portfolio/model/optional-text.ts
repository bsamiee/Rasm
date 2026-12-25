import { Option, Schema, SchemaTransformation, String } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const trimToNonEmpty = (text: Option.Option<string>) => text.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));

const optionalText = (schema: Schema.Codec<string> = Schema.NonEmptyString) => Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(schema), SchemaTransformation.transformOptional({ decode: trimToNonEmpty, encode: trimToNonEmpty })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { optionalText };
