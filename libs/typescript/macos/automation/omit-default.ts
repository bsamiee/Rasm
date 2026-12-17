import { Effect, Equal, Option, Schema, SchemaGetter } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const field = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Encoded'] & S['~type.make.in']) =>
    schema.pipe(Schema.toEncoded, Schema.optionalKey, Schema.decodeTo(schema, { decode: SchemaGetter.withDefault(Effect.succeed(value)), encode: SchemaGetter.transformOptional(Option.filter((held) => !Equal.equals(held, value))) }), Schema.withConstructorDefault(Effect.succeed(value)));
const optional = <S extends Schema.Top>(schema: S, value: S['Encoded']) =>
    schema.pipe(Schema.toEncoded, Schema.optionalKey, Schema.decodeTo(Schema.optionalKey(schema), { decode: SchemaGetter.passthrough(), encode: SchemaGetter.transformOptional(Option.filter((held) => !Equal.equals(held, value))) }));
const omitDefault = Object.assign(field, { list: <S extends Schema.Top>(item: S) => field(Schema.Array(item), []), optional });

// --- [EXPORTS] -------------------------------------------------------------------------

export { omitDefault };
