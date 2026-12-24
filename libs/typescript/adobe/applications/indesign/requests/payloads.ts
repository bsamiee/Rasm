import { Specifier } from '@rasm/object-model/specifier';
import { CharacterStyle } from '@rasm/typography/style/character';
import { UxpPeer } from '@rasm/uxp/peer';
import { type Brand, Effect, Option, Schema, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { Inspection } from '#/inspection/views';
import { PreflightProcess } from '#/preflight';
import { FindChangeMode } from '#/search/mode';

// --- [TYPES] ---------------------------------------------------------------------------

type Value<Leaf = typeof Enumerated.Type | typeof Located.Type> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };

// --- [NATIVE_VALUES]

const Enumerated = Schema.Struct({ type: Schema.String, member: Schema.String });
const Located = Schema.Struct({ specifier: Specifier.FromString });
const Nested = Schema.suspend(() => Codec);
const Codec: Schema.Codec<Value, Value<typeof Enumerated.Encoded | typeof Located.Encoded>> = Schema.Union([Enumerated, Located, Schema.String, Schema.Finite, Schema.Boolean, Schema.Null, Schema.Array(Nested), Schema.Record(Schema.String, Nested)]).annotate({
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string, nested preference record',
});
const Fields = Schema.Record(Schema.String, Codec);

// --- [REQUESTS]

class RequestSlice extends Schema.Class<RequestSlice, Brand.Brand<'Slice'>>('Slice')({ offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), limit: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) }) {
    of<A>(items: readonly A[]): readonly A[] {
        return items.slice(this.offset, Option.match(this.limit, { onNone: () => undefined, onSome: (limit) => this.offset + limit }));
    }
}
const slice = RequestSlice.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));

const Requests = Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: Schema.Struct({ target: Specifier.FromString, fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey), slice }),
        success: Schema.Union([Inspection.cases.Object, Inspection.cases.Items]),
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: Schema.Struct({ target: Specifier.FromString, values: Fields }), success: Written, failure: UxpPeer.Failure }),
    Tool.make('call', {
        description: 'Calls an object or collection method (add, remove, place, exportFile) in one undo step.',
        parameters: Schema.Struct({
            target: Specifier.FromString,
            collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target that holds method' })),
            method: Schema.String,
            arguments: Schema.Array(Codec).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            properties: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Fields written onto the returned object' })),
        }),
        success: Specifier.Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) })),
        failure: UxpPeer.Failure,
    }),
    Tool.make('find_change', {
        description: 'Finds matches and, when change is given, changes each in one undo step, with preferences reset before and restored after. scope takes a document, story, text, or page item, the current document when absent. slice cuts listed matches',
        parameters: Schema.Struct({
            mode: FindChangeMode,
            find: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Find preference fields of mode' })),
            change: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Change preference fields of mode' })),
            options: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Find/change option fields of mode' })),
            scope: Schema.OptionFromOptionalKey(Specifier.FromString),
            slice,
        }),
        success: Schema.Struct({ count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }), matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })) }),
        failure: UxpPeer.Failure,
    }),
    Tool.make('adjust', {
        description: 'Adds kerning, tracking, baseline shift, or mark offsets in one undo step. Text defaults refuse kerning',
        parameters: Schema.Struct({
            target: Schema.String.annotate({ description: 'Text or text container specifier, / for text defaults' }),
            deltas: Schema.Struct({
                kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
                tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
                baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
                marks: Schema.optionalKey(CharacterStyle.fields.marks.schema),
            }).check(Schema.isMinProperties(1)),
        }),
        success: Written,
        failure: UxpPeer.Failure,
    }),
    Tool.make('preflight', {
        description: 'Reads preflight issues per document, every open one with live preflight on when document is absent. With no profile, finished live results return at once, else a run under the live or working profile waits for its end',
        parameters: Schema.Struct({ document: Schema.OptionFromOptionalKey(Specifier.FromString), profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })) }),
        success: Schema.Array(PreflightProcess.Run),
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Requests };
