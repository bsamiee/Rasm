import { Specifier } from '@rasm/object-model/specifier';
import { TextStyle } from '@rasm/typography/style/text';
import { UxpPeer } from '@rasm/uxp/peer';
import { Effect, Option, Record, Schema, Struct } from 'effect';
import { RpcGroup } from 'effect/rpc';
import { Inspection, Slice } from '#/inspection/records.shared';
import { PreflightRun } from '#/preflight/records.shared';
import { FindChangeMode, Matches } from '#/search/records.shared';
import { Font, FontFile, KerningDeltas, KernRow, Run, StyleRuns } from '#/text/records.shared';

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
const Value = Object.assign(Codec, { Fields: Schema.Record(Schema.String, Codec), Enumerated, Located });

// --- [OBJECTS]

const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));
class Inspect extends Schema.Class<Inspect, { readonly brand: unique symbol }>('Inspect')({
    target: Specifier.FromString,
    fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey),
    slice: Slice.Every,
}) {
    static readonly Result = Inspection;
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
    static readonly Result = Matches;
}
class Preflight extends Schema.Class<Preflight, { readonly brand: unique symbol }>('Preflight')({
    document: Schema.OptionFromOptionalKey(Specifier.FromString),
    profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })),
}) {
    static readonly Result = Schema.Array(PreflightRun);
}

// --- [TYPESETTING]

class Adjust extends Schema.Class<Adjust, { readonly brand: unique symbol }>('Adjust')({ target: Schema.String.annotate({ description: 'Text or text container specifier, / for text defaults' }), deltas: KerningDeltas }) {
    static readonly Result = Written;
}
class Kerns extends Schema.Class<Kerns, { readonly brand: unique symbol }>('Kerns')({
    target: Schema.String,
    restore: Schema.OptionFromOptionalKey(Run),
    kerns: Schema.Array(KernRow),
}) {
    static readonly Result = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Int }));
}
class Runs extends Schema.Class<Runs, { readonly brand: unique symbol }>('Runs')({ target: Schema.String }) {
    static readonly Result = StyleRuns;
}
class FontName extends Schema.Class<FontName, { readonly brand: unique symbol }>('FontName')({ name: Schema.String }) {
    static readonly Result = Font;
}
class FontSource extends Schema.Class<FontSource, { readonly brand: unique symbol }>('FontSource')(Struct.Record(['name', 'text', 'file'], Schema.String)) {
    static readonly Result = Schema.Option(FontFile);
}
class Typeset extends Schema.Class<Typeset, { readonly brand: unique symbol }>('Typeset')({ target: Schema.String, settings: Schema.OptionFromOptionalKey(TextStyle.Partial.check(Schema.isMinProperties(1))) }) {
    static readonly Result = TextStyle;
    static readonly Rpcs = RpcGroup.make(UxpPeer.rpc('runs', Runs), UxpPeer.rpc('kerns', Kerns), UxpPeer.rpc('typeset', Typeset), UxpPeer.rpc('font', FontName), UxpPeer.rpc('fontSource', FontSource));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Adjust, Call, Change, FindChange, FontName, FontSource, Inspect, Kerns, Preflight, Runs, Typeset, Value };
