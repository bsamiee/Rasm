import { Effect, Equal, Option, Schema, SchemaGetter } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

function omitDefault<S extends Schema.Top>(schema: S, value: S['Encoded'], options: { readonly decode: 'absent' }): Schema.decodeTo<Schema.optionalKey<S>, Schema.optionalKey<Schema.toEncoded<S>>>;
function omitDefault<S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Encoded'] & S['~type.make.in'], options?: { readonly decode: 'default' }): Schema.withConstructorDefault<Schema.decodeTo<S, Schema.optionalKey<Schema.toEncoded<S>>>>;
function omitDefault<S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Encoded'] & S['~type.make.in'], options?: { readonly decode: 'default' | 'absent' }) {
    const wire = schema.pipe(Schema.toEncoded, Schema.optionalKey);
    const encode = SchemaGetter.transformOptional((encoded: Option.Option<S['Encoded']>) => Option.filter(encoded, (each) => !Equal.equals(each, value)));
    return options?.decode === 'absent' ? wire.pipe(Schema.decodeTo(Schema.optionalKey(schema), { decode: SchemaGetter.passthrough(), encode })) : wire.pipe(Schema.decodeTo(schema, { decode: SchemaGetter.withDefault(Effect.succeed(value)), encode }), Schema.withConstructorDefault(Effect.succeed(value)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { omitDefault };
