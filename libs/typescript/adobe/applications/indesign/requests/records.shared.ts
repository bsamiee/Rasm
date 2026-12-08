import { Specifier } from '@rasm/object-model/specifier';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, Option, Record, Schema, Struct } from 'effect';
import { Items, ObjectView, Slice } from '#/inspection/records.shared';
import { PreflightProcess } from '#/preflight/records.shared';
import { FindChangeMode } from '#/search/records.shared';

// --- [TYPES] ---------------------------------------------------------------------------

type Value<Leaf = Enumerated | Located> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };

// --- [MODELS] --------------------------------------------------------------------------

// --- [VALUES]

class Enumerated extends Schema.Opaque<Enumerated>()(Schema.Struct({ type: Schema.String, member: Schema.String })) {}
class Located extends Schema.Opaque<Located>()(Schema.Struct({ specifier: Specifier.FromString })) {}
const Nested = Schema.suspend(() => Codec);
const Codec: Schema.Codec<Value, Value<Enumerated | { readonly specifier: string }>> = Schema.Union([Enumerated, Located, Schema.String, Schema.Finite, Schema.Boolean, Schema.Null, Schema.Array(Nested), Schema.Record(Schema.String, Nested)]).annotate({
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string, nested preference record',
});
const Value = Object.assign(Codec, { Fields: Schema.Record(Schema.String, Codec) });

// --- [OBJECTS]

const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));
class Inspect extends Schema.Class<Inspect, { readonly brand: unique symbol }>('Inspect')({
    target: Specifier.FromString,
    fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey),
    slice: Slice.Every,
}) {
    static readonly Result = Schema.Union([ObjectView, Items]);
}
class Change extends Schema.Class<Change, { readonly brand: unique symbol }>('Change')({ target: Specifier.FromString, values: Value.Fields }) {
    static readonly Result = Written;

    get label(): string {
        return `Change ${Record.keys(this.values).join(', ')} of ${this.target.leaf}`;
    }
}
class Call extends Schema.Class<Call, { readonly brand: unique symbol }>('Call')({
    target: Specifier.FromString,
    collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target that holds method' })),
    method: Schema.String,
    arguments: Schema.Array(Value).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    properties: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Fields written onto the returned object' })),
}) {
    static readonly Result = Specifier.Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) }));

    get label(): string {
        return `Call ${[...Option.toArray(this.collection), this.method].join(' ')} of ${this.target.leaf}`;
    }
}

// --- [SEARCH]

class FindChange extends Schema.Class<FindChange, { readonly brand: unique symbol }>('FindChange')({
    mode: FindChangeMode,
    find: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find preference fields of mode' })),
    change: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Change preference fields of mode' })),
    options: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find/change option fields of mode' })),
    scope: Schema.OptionFromOptionalKey(Specifier.FromString),
    slice: Slice.Every,
}) {
    static readonly Result = Schema.Struct({
        count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }),
        matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })),
    });
}
class Preflight extends Schema.Class<Preflight, { readonly brand: unique symbol }>('Preflight')({
    document: Schema.OptionFromOptionalKey(Specifier.FromString),
    profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })),
}) {
    static readonly Result = Schema.Array(PreflightProcess.Run);
}

// --- [TYPESETTING]

class Adjust extends Schema.Class<Adjust, { readonly brand: unique symbol }>('Adjust')({
    target: Schema.String.annotate({ description: 'Text or text container specifier, / for text defaults' }),
    deltas: Schema.Struct({
        kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
        tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
        baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
        marks: Schema.optionalKey(CharacterStyle.fields.marks.schema),
    }).check(Schema.isMinProperties(1)),
}) {
    static readonly Result = Written;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Adjust, Call, Change, Enumerated, FindChange, Inspect, Located, Preflight };
