import { Option, Schema, SchemaTransformation, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const stated = (given: Option.Option<string>) => given.pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));
const of = <S extends Schema.Codec<string, string>>(kept: S) => Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(kept), SchemaTransformation.transformOptional({ decode: stated, encode: stated })));
const Prose = Object.assign(of(Schema.NonEmptyString), { of });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Prose };
