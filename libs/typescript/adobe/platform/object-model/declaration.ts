import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Function, Option, Order, Record, Result, Schema, String, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Unstated = Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)));
const Bounds = Struct.Record(['minimum', 'maximum'], Schema.OptionFromOptionalKey(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeedNone)));
const Typed = Schema.Struct({
    name: Schema.String,
    description: Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    type: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Type as the source spells it, a method its return type' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    ...Bounds,
});
const Tagged = { version: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Host version the source tags the declaration with' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)) };
const Member = { ...Tagged, static: Unstated, async: Unstated.annotate({ description: 'Answers with a promise' }) };
const Parameter = Typed.pipe(Schema.fieldsAssign({ optional: Unstated })).annotate({ identifier: 'Parameter' });
const Field = Typed.pipe(Schema.fieldsAssign({ ...Member, readonly: Schema.Boolean, optional: Unstated })).annotate({ identifier: 'Field' });
const Method = Typed.pipe(Schema.fieldsAssign({ ...Member, parameters: Schema.Array(Parameter) })).annotate({ identifier: 'Method' });
const Named = Schema.Array(Schema.String).annotate({ description: 'Classes and enumerations a string names, empty where the value takes a string' });
const Model = Schema.Struct({
    classes: Schema.Record(
        Schema.String,
        Schema.Struct({
            fields: Schema.Record(
                Schema.String,
                Schema.Struct({
                    settable: Schema.Boolean,
                    ...Struct.Record(['collection', 'array'], Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Element class of a collection or array field' }))),
                    classes: Named,
                }),
            ),
            methods: Schema.Record(Schema.String, Schema.Array(Named).annotate({ description: 'Per parameter, across every overload' })),
        }),
    ),
    enumerations: Schema.Record(Schema.String, Schema.Array(Schema.String).annotate({ description: 'One name per enumerator' })),
}).annotate({ identifier: 'Model', description: 'Fields and methods per class and the enumerators per enumeration a host object read or write takes from its declarations' });
const Declared = Schema.TaggedUnion({
    Index: { classes: Schema.Array(Schema.String), enumerations: Schema.Array(Schema.String) },
    Class: {
        name: Schema.String,
        description: Typed.fields.description,
        ...Tagged,
        parents: Schema.Array(Schema.String).annotate({ description: 'Superclasses, nearest first' }),
        constructible: Schema.Boolean,
        fields: Schema.Array(Field),
        methods: Schema.Array(Method),
    },
    Enumeration: { name: Schema.String, description: Typed.fields.description, ...Tagged, members: Schema.Array(Schema.Struct({ name: Schema.String, description: Typed.fields.description, value: Schema.OptionFromOptionalKey(Schema.Union([Schema.String, Schema.Finite])) })) },
});
const Definition = Schema.Union([Declared.cases.Class, Declared.cases.Enumeration]);
const catalog = <A, P>(table: Record.ReadonlyRecord<string, A>, define: (entry: A) => P, isEnumeration: (entry: A) => boolean) => {
    const [enumerations, classes] = Record.partition(table, (entry) => (isEnumeration(entry) ? Result.succeed(entry) : Result.fail(entry)));
    return {
        index: Declared.cases.Index.make(Record.map({ classes, enumerations }, (held) => Array.sort(Record.keys(held), Order.String))),
        definition: (name: string) => Unmatched.single(Record.toEntries(table), 'class or enumeration', Option.some(name), ([key]) => [key]).pipe(Effect.map(([, found]) => define(found))),
    };
};
const Declaration = Object.assign(Declared, {
    Field,
    Method,
    Parameter,
    Definition,
    Model,
    catalog,
    catalogOf: <P extends typeof Definition.Type>(definitions: Record.ReadonlyRecord<string, P>) => catalog(definitions, Function.identity, Declared.guards.Enumeration),
    trim: (text: string | undefined) => Option.filter(Option.map(Option.fromUndefinedOr(text), String.trim), String.isNonEmpty),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declaration };
