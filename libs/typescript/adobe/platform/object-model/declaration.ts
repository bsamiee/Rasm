import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Option, Order, Record, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Unstated = Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)));
const OptionalText = Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeedNone));
const Typed = Schema.Struct({
    name: Schema.String,
    description: OptionalText,
    type: OptionalText,
    ...Struct.Record(['minimum', 'maximum'], Schema.OptionFromOptionalKey(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
});
const Member = { version: OptionalText, static: Unstated, async: Unstated };
const Parameter = Typed.pipe(Schema.fieldsAssign({ optional: Unstated }));
const Field = Typed.pipe(Schema.fieldsAssign({ ...Member, readonly: Schema.Boolean, optional: Unstated }));
const Method = Typed.pipe(Schema.fieldsAssign({ ...Member, parameters: Schema.Array(Parameter) }));
const Declared = Schema.TaggedUnion({
    Index: Struct.Record(['classes', 'enumerations'], Schema.Array(Schema.String)),
    Class: {
        name: Schema.String,
        description: OptionalText,
        version: OptionalText,
        parents: Schema.Array(Schema.String),
        constructible: Schema.Boolean,
        fields: Schema.Array(Field),
        methods: Schema.Array(Method),
    },
    Enumeration: {
        name: Schema.String,
        description: OptionalText,
        version: OptionalText,
        members: Schema.Array(Schema.Struct({ name: Schema.String, description: OptionalText, value: Schema.OptionFromOptionalKey(Schema.Union([Schema.String, Schema.Finite])) })),
    },
});
const Declaration = Object.assign(Declared, {
    Field,
    Method,
    Parameter,
    Definition: Schema.Union([Declared.cases.Class, Declared.cases.Enumeration]),
    Model: Schema.Struct({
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
    }),
    catalog: <C extends typeof Declared.cases.Class.Type = never, E extends typeof Declared.cases.Enumeration.Type = never>(classes: Record.ReadonlyRecord<string, C | (() => C)>, enumerations: Record.ReadonlyRecord<string, E | (() => E)> = Record.empty()) => {
        const entries = Record.toEntries({ ...classes, ...enumerations });
        return {
            index: Declared.cases.Index.make(Record.map({ classes: Record.keys(classes), enumerations: Record.keys(enumerations) }, Array.sort(Order.String))),
            definition: (name: string) => Unmatched.single(entries, 'class or enumeration', Option.some(name), ([key]) => [key]).pipe(Effect.map(([, found]) => (typeof found === 'function' ? found() : found))),
        };
    },
    trim: (text: string | undefined) => Option.fromUndefinedOr(text).pipe(Option.map(String.trim), Option.filter(String.isNonEmpty)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declaration };
