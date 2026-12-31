import { Effect, Option, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Flag = Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)));
const Text = Schema.String.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone));
const NamedFields = { name: Schema.String, description: Text };
const TypedFields = { ...NamedFields, type: Text, optional: Flag, ...Struct.Record(['minimum', 'maximum'], Schema.Finite.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone))) };
const Field = Schema.Struct({ ...TypedFields, version: Text, static: Flag, async: Flag, readonly: Schema.Boolean });
const Parameter = Schema.Struct(TypedFields);
const Method = Schema.Struct({ ...Struct.omit(Field.fields, ['readonly', 'optional']), parameters: Schema.Array(Parameter) });

const Declaration = Object.assign(
    Schema.TaggedUnion({
        Index: Struct.Record(['classes', 'enumerations'], Schema.Array(Schema.String)),
        Class: { ...NamedFields, version: Text, parents: Schema.Array(Schema.String), constructible: Schema.Boolean, fields: Schema.Array(Field), methods: Schema.Array(Method) },
        Enumeration: { ...NamedFields, version: Text, members: Schema.Array(Schema.Struct({ ...NamedFields, value: Schema.OptionFromOptionalKey(Schema.Union([Schema.String, Schema.Finite])) })) },
    }),
    { Field, Method, Parameter, TrimmedText: Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding })) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declaration };
