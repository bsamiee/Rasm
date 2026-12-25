import { Effect, Option, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Flag = Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)));
const Text = Schema.String.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone));
const Named = { name: Schema.String, description: Text };
const Typed = { ...Named, type: Text, optional: Flag, ...Struct.Record(['minimum', 'maximum'], Schema.Finite.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone))) };
const Parameter = Schema.Struct(Typed);
const Field = Schema.Struct({ ...Typed, version: Text, static: Flag, async: Flag, readonly: Schema.Boolean });
const Method = Schema.Struct({ ...Struct.omit(Field.fields, ['readonly', 'optional']), parameters: Schema.Array(Parameter) });
const Declaration = Object.assign(
    Schema.TaggedUnion({
        Index: Struct.Record(['classes', 'enumerations'], Schema.Array(Schema.String)),
        Class: { ...Named, version: Text, parents: Schema.Array(Schema.String), constructible: Schema.Boolean, fields: Schema.Array(Field), methods: Schema.Array(Method) },
        Enumeration: { ...Named, version: Text, members: Schema.Array(Schema.Struct({ ...Named, value: Schema.OptionFromOptionalKey(Schema.Union([Schema.String, Schema.Finite])) })) },
    }),
    { Field, Method, Parameter, TrimmedText: Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding })) },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declaration };
