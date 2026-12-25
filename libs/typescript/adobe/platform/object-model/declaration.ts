import { Array, Effect, Formatter, Option, Record, Result, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const OptionalFlag = Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)));
const OptionalText = Schema.String.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone));
const Named = { name: Schema.String, description: OptionalText };
const Typed = { ...Named, type: OptionalText, ...Struct.Record(['minimum', 'maximum'], Schema.Finite.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone))) };
const Member = { version: OptionalText, static: OptionalFlag, async: OptionalFlag };
const Parameter = Schema.Struct({ ...Typed, optional: OptionalFlag });
const Field = Schema.Struct({ ...Typed, ...Member, readonly: Schema.Boolean, optional: OptionalFlag });
const Method = Schema.Struct({ ...Typed, ...Member, parameters: Schema.Array(Parameter) });
const Declared = Schema.TaggedUnion({
    Index: Struct.Record(['classes', 'enumerations'], Schema.Array(Schema.String)),
    Class: { ...Named, version: OptionalText, parents: Schema.Array(Schema.String), constructible: Schema.Boolean, fields: Schema.Array(Field), methods: Schema.Array(Method) },
    Enumeration: { ...Named, version: OptionalText, members: Schema.Struct({ ...Named, value: Schema.Union([Schema.String, Schema.Finite]).pipe(Schema.OptionFromOptionalKey) }).pipe(Schema.Array) },
});
const FieldModel = Schema.Struct({ settable: Schema.Boolean, ...Struct.Record(['collection', 'array'], Schema.OptionFromOptionalKey(Schema.String)), classes: Schema.Array(Schema.String) });
const ParameterModel = Schema.String.pipe(Schema.Array, Schema.Array);
const Model = Schema.Struct({ classes: Schema.Record(Schema.String, Schema.Struct({ fields: Schema.Record(Schema.String, FieldModel), methods: Schema.Record(Schema.String, ParameterModel) })), enumerations: Schema.Record(Schema.String, Schema.Array(Schema.String)) });
const PackedModel = Schema.Struct({
    fields: Schema.Array(Schema.Tuple([Schema.String, FieldModel])),
    methods: Schema.Array(Schema.Tuple([Schema.String, ParameterModel])),
    classes: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['fields', 'methods'], Schema.Array(Schema.Int)))),
    enumerations: Model.fields.enumerations,
});
const Declaration = Object.assign(Declared, {
    Field,
    Method,
    Parameter,
    TrimmedText: Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding })),
    Model,
    ModelJson: Schema.fromJsonString(PackedModel).pipe(
        Schema.decodeTo(Schema.toType(Model), {
            decode: SchemaGetter.transform(({ fields, methods, classes, enumerations }) => ({
                classes: Record.map(classes, (held) => ({ fields: Record.fromEntries(held.fields.flatMap((at) => Array.fromNullishOr(fields[at]))), methods: Record.fromEntries(held.methods.flatMap((at) => Array.fromNullishOr(methods[at]))) })),
                enumerations,
            })),
            encode: SchemaGetter.transform(({ classes, enumerations }) => {
                const fields = packMembers(Record.map(classes, Struct.get('fields')));
                const methods = packMembers(Record.map(classes, Struct.get('methods')));
                return { fields: fields.distinct, methods: methods.distinct, classes: Record.map(classes, (_, kind) => ({ fields: fields.positions[kind] ?? [], methods: methods.positions[kind] ?? [] })), enumerations };
            }),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const packMembers = <A>(classes: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, A>>) => {
    const keyed = Record.map(classes, (members) => Record.toEntries(members).map((member) => [Formatter.formatJson(member), member] as const));
    const distinct = Record.fromEntries(Record.values(keyed).flat());
    const positions = Record.fromIterableWith(Record.keys(distinct).entries(), ([at, key]) => [key, at] as const);
    return {
        distinct: Record.values(distinct),
        positions: Record.map(
            keyed,
            Array.filterMap(([key]) => Result.fromNullishOr(positions[key], () => key)),
        ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declaration };
