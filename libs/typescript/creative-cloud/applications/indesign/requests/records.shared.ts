import { Reference, Specifier } from '@rasm/object-model/specifier';
import { TextStyle } from '@rasm/typography/style/text';
import { request, Written } from '@rasm/uxp/requests';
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
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string measurement, record of nested preferences',
});
const Value = Object.assign(Codec, { Fields: Schema.Record(Schema.String, Codec), Enumerated, Located });

// --- [OBJECTS]

class Inspect extends Schema.Class<Inspect, { readonly brand: unique symbol }>('Inspect')({
    target: Specifier.FromString.annotate({ description: 'Object or collection specifier' }),
    fields: Schema.OptionFromOptionalKey(Schema.NonEmptyArray(Schema.String).annotate({ description: 'Fields to read' })),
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
    target: Specifier.FromString.annotate({ description: 'Object, or owner of collection' }),
    collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target, its method called in place of the object method' })),
    method: Schema.String.annotate({ description: 'Method name' }),
    arguments: Schema.Array(Value)
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed([])))
        .annotate({ description: 'Positional arguments' }),
    properties: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Fields written onto returned object' })),
}) {
    static readonly Result = Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) }));

    get label(): string {
        return `Call ${[...Option.toArray(this.collection), this.method].join(' ')} of ${this.target.leaf}`;
    }
}

// --- [SEARCH]

class FindChange extends Schema.Class<FindChange, { readonly brand: unique symbol }>('FindChange')({
    mode: FindChangeMode,
    find: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find preference fields (pattern, format criteria)' })),
    change: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Change preference fields for every match' })),
    options: Schema.OptionFromOptionalKey(Value.Fields.annotate({ description: 'Find/change option fields' })),
    scope: Schema.OptionFromOptionalKey(Specifier.FromString.annotate({ description: 'Document, story, text, or page item to search' })),
    slice: Slice.Every,
}) {
    static readonly Result = Matches;
}
class Preflight extends Schema.Class<Preflight, { readonly brand: unique symbol }>('Preflight')({
    document: Schema.OptionFromOptionalKey(Specifier.FromString.annotate({ description: 'Open document' })),
    profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Profile name in any case' })),
}) {
    static readonly Result = Schema.Array(PreflightRun);
}

// --- [TYPESETTING]

const TextTarget = Schema.String.annotate({ description: 'Text or text container specifier' });
class Adjust extends Schema.Class<Adjust, { readonly brand: unique symbol }>('Adjust')({ target: TextTarget, deltas: KerningDeltas }) {
    static readonly Result = Written;
}
class Kerns extends Schema.Class<Kerns, { readonly brand: unique symbol }>('Kerns')({
    target: TextTarget,
    restore: Schema.OptionFromOptionalKey(Run.annotate({ description: 'Characters returned to metrics kerning before rows write, manual kerning included' })),
    kerns: Schema.Array(KernRow).annotate({ description: 'Written at insertion points and their runs, rows at nonzero manual kerning kept' }),
}) {
    static readonly Result = Reference.mapFields(Struct.assign({ written: Schema.Int }));
}
class Runs extends Schema.Class<Runs, { readonly brand: unique symbol }>('Runs')({ target: TextTarget }) {
    static readonly Result = StyleRuns;
}
class FontName extends Schema.Class<FontName, { readonly brand: unique symbol }>('FontName')({ name: Schema.String.annotate({ description: 'Font, PostScript, or full name, family name selects its Regular or first face' }) }) {
    static readonly Result = Font;
}
class FontSource extends Schema.Class<FontSource, { readonly brand: unique symbol }>('FontSource')({
    name: FontName.fields.name,
    text: Schema.String.annotate({ description: 'Subset characters for unreadable font files' }),
    file: Schema.String.annotate({ description: 'Path the subset of an unreadable font file is written to' }),
}) {
    static readonly Result = Schema.Option(FontFile).annotate({ description: 'Face file to shape with, absent for a font not installed' });
}
class Typeset extends Schema.Class<Typeset, { readonly brand: unique symbol }>('Typeset')({ target: TextTarget, settings: Schema.OptionFromOptionalKey(TextStyle.Partial.check(Schema.isMinProperties(1))) }) {
    static readonly Result = TextStyle;
    static readonly Rpcs = RpcGroup.make(request('runs', Runs), request('kerns', Kerns), request('typeset', Typeset), request('font', FontName), request('fontSource', FontSource));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Adjust, Call, Change, FindChange, FontName, FontSource, Inspect, Kerns, Preflight, Runs, Typeset, Value };
