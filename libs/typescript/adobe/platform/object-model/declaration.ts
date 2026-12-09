import { SearchError } from '@rasm/search/errors';
import { Array, Effect, type Function, Option, Order, Predicate, Record, Schema, SchemaGetter, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const TrimmedText = Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding }));

const OptionalFlag = Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)));
const OptionalText = Schema.String.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone));
const Named = { name: Schema.String, description: OptionalText };
const Typed = {
    ...Named,
    type: OptionalText,
    ...Struct.Record(['minimum', 'maximum'], Schema.Finite.pipe(Schema.OptionFromOptionalKey, Schema.withConstructorDefault(Effect.succeedNone))),
};
const Member = { version: OptionalText, static: OptionalFlag, async: OptionalFlag };
const Parameter = Schema.Struct({ ...Typed, optional: OptionalFlag });
const Field = Schema.Struct({ ...Typed, ...Member, readonly: Schema.Boolean, optional: OptionalFlag });
const Method = Schema.Struct({ ...Typed, ...Member, parameters: Schema.Array(Parameter) });
const Declared = Schema.TaggedUnion({
    Index: Struct.Record(['classes', 'enumerations'], Schema.Array(Schema.String)),
    Class: {
        ...Named,
        version: OptionalText,
        parents: Schema.Array(Schema.String),
        constructible: Schema.Boolean,
        fields: Schema.Array(Field),
        methods: Schema.Array(Method),
    },
    Enumeration: {
        ...Named,
        version: OptionalText,
        members: Schema.Struct({ ...Named, value: Schema.Union([Schema.String, Schema.Finite]).pipe(Schema.OptionFromOptionalKey) }).pipe(Schema.Array),
    },
});
const Model = Schema.Struct({
    classes: Schema.Record(
        Schema.String,
        Schema.Struct({
            fields: Schema.Record(
                Schema.String,
                Schema.Struct({
                    settable: Schema.Boolean,
                    ...Struct.Record(['collection', 'array'], Schema.OptionFromOptionalKey(Schema.String)),
                    classes: Schema.Array(Schema.String),
                }),
            ),
            methods: Schema.Record(Schema.String, Schema.String.pipe(Schema.Array, Schema.Array)),
        }),
    ),
    enumerations: Schema.Record(Schema.String, Schema.Array(Schema.String)),
});
const Declaration = Object.assign(Declared, {
    Field,
    Method,
    Parameter,
    TrimmedText,
    Model,
    ModelJson: Schema.fromJsonString(Model),
    catalog: <C extends typeof Declared.cases.Class.Type = never, E extends typeof Declared.cases.Enumeration.Type = never>(classes: Record.ReadonlyRecord<string, C | Function.LazyArg<C>>, enumerations: Record.ReadonlyRecord<string, E | Function.LazyArg<E>> = Record.empty()) => {
        const entries = [...Record.toEntries(classes), ...Record.toEntries(enumerations)];
        return {
            index: Declared.cases.Index.make(Record.map({ classes: Record.keys(classes), enumerations: Record.keys(enumerations) }, Array.sort(Order.String))),
            definition: (name: string) => SearchError.single(entries, { subject: 'class or enumeration', query: Option.some(name), names: ([key]) => [key] }).pipe(Effect.map(([, found]) => (Predicate.isFunction(found) ? found() : found))),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declaration };
