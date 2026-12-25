import { Effect, Equal, Option, Schema, SchemaGetter } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unless = <A>(value: A) => SchemaGetter.transformOptional((held: Option.Option<A>) => Option.filter(held, (stated) => !Equal.equals(stated, value)));

const omitDefault = Object.assign(
    <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Encoded'] & S['~type.make.in']) =>
        schema.pipe(Schema.toEncoded, Schema.optionalKey, Schema.decodeTo(schema, { decode: SchemaGetter.withDefault(Effect.succeed(value)), encode: unless(value) }), Schema.withConstructorDefault(Effect.succeed(value))),
    { optional: <S extends Schema.Top>(schema: S, value: S['Encoded']) => schema.pipe(Schema.toEncoded, Schema.optionalKey, Schema.decodeTo(Schema.optionalKey(schema), { decode: SchemaGetter.passthrough(), encode: unless(value) })) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { omitDefault };
