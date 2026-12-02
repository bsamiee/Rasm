import { Reference } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Effect, Option, Schema, Struct } from 'effect';
import { Color, Gradient, MixedInk, MixedInkGroup, Swatch, Tint } from '#/color/records.shared';
import { Document, Layer, Link, MasterSpread, Page, Spread } from '#/document/records.shared';
import { PreflightProcess } from '#/preflight/records.shared';
import { Collection, type Fields } from '#/scripting/records.shared';
import { CellStyle, CharacterStyle, ObjectStyle, ParagraphStyle, TableStyle } from '#/styles/records.shared';
import { Font, Story, Text } from '#/text/records.shared';

// --- [MODELS] --------------------------------------------------------------------------

class Slice extends Schema.Class<Slice, { readonly brand: unique symbol }>('Slice')({
    offset: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)))
        .annotate({ description: 'Items skipped' }),
    limit: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0)).annotate({ description: 'Items returned' })),
}) {
    static readonly Every = Slice.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));

    of<A>(items: readonly A[]): readonly A[] {
        return items.slice(this.offset, Option.getOrUndefined(Option.map(this.limit, (limit) => this.offset + limit)));
    }
}
class Application extends Schema.TaggedClass<Application, { readonly brand: unique symbol }>()('Application', {
    version: Schema.String,
    toolBoxTools: Schema.Struct({ currentTool: Schema.String, currentToolName: Schema.String, currentToolHint: Schema.String, tools: Schema.Array(Schema.String) } satisfies Fields<indesign.ToolBox, 'tools'>),
    panels: Schema.Array(Schema.String),
    documents: Schema.Array(Reference.mapFields(Struct.assign(Struct.pick(Document.fields, ['saved', 'modified', 'fullName', 'windows'])))),
    current: Schema.OptionFromOptionalKey(
        Schema.Struct({
            document: Schema.String,
            window: Schema.OptionFromOptionalKey(Schema.String),
            selection: Schema.Array(Reference.mapFields(Struct.assign({ contents: Schema.OptionFromOptionalKey(Schema.Json), parentStory: Schema.OptionFromOptionalKey(Reference), overrides: Schema.OptionFromOptionalKey(Text.fields.overrides) }))),
            overset: Document.fields.overset,
            undo: Schema.Struct({ mode: Schema.String, name: Schema.String, history: Schema.Array(Schema.String) }),
        }),
    ),
} satisfies Fields<indesign.Application, 'current'>) {}
const Readings = Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Result(Schema.Json, Schema.Defect()) }));
const View = Schema.Union([Application, Document, Page, Spread, MasterSpread, Layer, Link, Story, Text, Font, ParagraphStyle, CharacterStyle, ObjectStyle, TableStyle, CellStyle, Swatch, Color, Tint, Gradient, MixedInk, MixedInkGroup, PreflightProcess]).pipe(Schema.toTaggedUnion('_tag'));
class ObjectView extends Schema.Opaque<ObjectView>()(Schema.TaggedStruct('Object', { ...Reference.fields, view: Schema.OptionFromOptionalKey(View), fields: Readings, collections: Schema.Array(Collection.mapFields(Struct.assign({ name: Schema.String }))) })) {}
class Items extends Schema.Opaque<Items>()(Schema.TaggedStruct('Items', { specifier: Schema.String, total: Schema.Int, items: Schema.Array(Reference.mapFields(Struct.assign({ fields: Readings }))) })) {}
const Inspection = Object.assign(Schema.Union([ObjectView, Items]), { Readings, View, Object: ObjectView, Items });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Application, Inspection, Slice };
