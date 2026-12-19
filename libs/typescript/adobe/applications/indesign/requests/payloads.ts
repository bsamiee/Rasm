import { Specifier } from '@rasm/object-model/specifier';
import { CharacterStyle } from '@rasm/typography/style/character';
import { type Brand, Effect, Option, Record, Schema, Struct } from 'effect';
import { Inspection } from '#/inspection/views';
import { preflight } from '#/preflight';
import { FindChangeMode } from '#/search/mode';

// --- [TYPES] ---------------------------------------------------------------------------

type Value<Leaf = Enumerated | Located> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };
type RequestPayloads = { readonly [K in keyof typeof RequestPayloads]: (typeof RequestPayloads)[K]['Type'] };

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

class Slice extends Schema.Class<Slice, Brand.Brand<'Slice'>>('Slice')({ offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), limit: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) }) {
    of<A>(items: readonly A[]): readonly A[] {
        return items.slice(this.offset, Option.match(this.limit, { onNone: () => undefined, onSome: (limit) => this.offset + limit }));
    }
}
const slice = Slice.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));
class Inspect extends Schema.Opaque<Inspect>()(Schema.Struct({ target: Specifier.FromString, fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey), slice })) {
    static readonly Result = Schema.Union([Inspection.cases.Object, Inspection.cases.Items]);
}
class Change extends Schema.Opaque<Change>()(Schema.Struct({ target: Specifier.FromString, values: Value.Fields })) {
    static readonly Result = Written;
    static readonly label = (request: Change): string => `Change ${Record.keys(request.values).join(', ')} of ${request.target.leaf}`;
}
class Call extends Schema.Opaque<Call>()(
    Schema.Struct({
        target: Specifier.FromString,
        collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target that holds method' })),
        method: Schema.String,
        arguments: Schema.Array(Value).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        properties: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Fields written onto the returned object' })),
    }),
) {
    static readonly Result = Specifier.Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) }));
    static readonly label = (request: Call): string => `Call ${[...Option.toArray(request.collection), request.method].join(' ')} of ${request.target.leaf}`;
}

// --- [SEARCH]

class FindChange extends Schema.Opaque<FindChange>()(
    Schema.Struct({
        mode: FindChangeMode,
        find: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find preference fields of mode' })),
        change: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Change preference fields of mode' })),
        options: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find/change option fields of mode' })),
        scope: Schema.OptionFromOptionalKey(Specifier.FromString),
        slice,
    }),
) {
    static readonly Result = Schema.Struct({ count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }), matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })) });
}
class Preflight extends Schema.Opaque<Preflight>()(Schema.Struct({ document: Schema.OptionFromOptionalKey(Specifier.FromString), profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })) })) {
    static readonly Result = Schema.Array(preflight.PreflightProcess.Run);
}

// --- [TYPESETTING]

class Adjust extends Schema.Opaque<Adjust>()(
    Schema.Struct({
        target: Schema.String.annotate({ description: 'Text or text container specifier, / for text defaults' }),
        deltas: Schema.Struct({
            kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
            tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
            baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
            marks: Schema.optionalKey(CharacterStyle.fields.marks.schema),
        }).check(Schema.isMinProperties(1)),
    }),
) {
    static readonly Result = Written;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const RequestPayloads = { Adjust, Call, Change, Enumerated, FindChange, Inspect, Located, Preflight } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { RequestPayloads };
