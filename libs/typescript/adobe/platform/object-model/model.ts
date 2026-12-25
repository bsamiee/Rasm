import { Array, Formatter, Number, Order, Predicate, Record, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Classes = Schema.Array(Schema.String);
const Field = Schema.Struct({ setter: Schema.OptionFromOptionalKey(Classes), collection: Schema.OptionFromOptionalKey(Schema.String), array: Schema.OptionFromOptionalKey(Schema.NonEmptyArray(Schema.String)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const byClass = <A, I>(member: Schema.Codec<A, I>) =>
    Schema.Struct({ members: Schema.Array(Schema.Tuple([Schema.String, member])), classes: Schema.Record(Schema.String, Schema.Array(Schema.Int)) }).pipe(
        Schema.decodeTo(
            Schema.declare((value): value is Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, A>> => Predicate.isObject(value)),
            SchemaTransformation.transform({
                decode: ({ members, classes }) => Record.map(classes, (positions) => Record.fromEntries(Array.flatMapNullishOr(positions, (index) => members[index]))),
                encode: (classes) => {
                    const keyed = Record.map(classes, (members) => Record.toEntries(members).map((entry) => [Formatter.formatJson(entry), entry] as const));
                    const uses = Array.groupBy(Record.values(keyed).flat(), ([key]) => key);
                    const byUse = Array.sortWith(Record.toEntries(uses), ([, entries]) => entries.length, Order.flip(Number.Order));
                    const positions = new Map(byUse.map(([key], index) => [key, index]));
                    return { members: byUse.map(([, [[, entry]]]) => entry), classes: Record.map(keyed, (entries) => Array.flatMapNullishOr(entries, ([key]) => positions.get(key))) };
                },
            }),
        ),
    );

const ObjectModel = Schema.Struct({ fields: byClass(Field), methods: byClass(Schema.Array(Classes)), enumerations: Schema.Record(Schema.String, Classes) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ObjectModel };
