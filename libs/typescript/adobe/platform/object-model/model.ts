import { Array, Formatter, Record, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Field = Schema.Struct({ settable: Schema.Boolean, collection: Schema.OptionFromOptionalKey(Schema.String), array: Schema.OptionFromOptionalKey(Schema.NonEmptyArray(Schema.String)), classes: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ofClasses = <A, I>(member: Schema.Codec<A, I>) =>
    Schema.Struct({ members: Schema.Array(Schema.Tuple([Schema.String, member])), classes: Schema.Record(Schema.String, Schema.Array(Schema.Int)) }).pipe(
        Schema.decodeTo(
            Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.toType(member))),
            SchemaTransformation.transform({
                decode: ({ members, classes }) => Record.map(classes, (held) => Record.fromEntries(held.flatMap((at) => Array.fromNullishOr(members[at])))),
                encode: (classes) => {
                    const keyed = Record.map(classes, (members) => Record.toEntries(members).map((entry) => [Formatter.formatJson(entry), entry] as const));
                    const distinct = Record.fromEntries(Record.values(keyed).flat());
                    const positions = Record.fromIterableWith(Record.keys(distinct).entries(), ([at, key]) => [key, at] as const);
                    return { members: Record.values(distinct), classes: Record.map(keyed, (entries) => entries.flatMap(([key]) => Array.fromNullishOr(positions[key]))) };
                },
            }),
        ),
    );

const ObjectModel = Schema.Struct({ fields: ofClasses(Field), methods: Schema.String.pipe(Schema.Array, Schema.Array, ofClasses), enumerations: Schema.Record(Schema.String, Schema.Array(Schema.String)) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectModel };
