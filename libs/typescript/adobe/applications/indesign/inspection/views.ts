import { Specifier } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Effect, Number, Option, Schema, Struct } from 'effect';
import { preflight } from '#/preflight';
import { Collection } from '#/scripting/collection';
import type { Properties } from '#/scripting/properties';
import { TextSettings } from '#/text/settings';

// --- [MODELS] --------------------------------------------------------------------------

// --- [DOCUMENT]

class Extent extends Schema.Class<Extent, { readonly brand: unique symbol }>('Extent')(Struct.Record(['top', 'left', 'bottom', 'right'], Schema.Finite)) {}
class Layer extends Schema.TaggedClass<Layer, { readonly brand: unique symbol }>()('Layer', {
    index: Schema.Int,
    ...Struct.Record(['visible', 'locked', 'printable', 'ignoreWrap'] satisfies readonly (keyof indesign.Layer)[], Schema.Boolean),
    layerColor: Schema.Json,
    pageItems: Collection,
} satisfies Properties<indesign.Layer>) {}
class Link extends Schema.TaggedClass<Link, { readonly brand: unique symbol }>()('Link', {
    status: Schema.String,
    filePath: Schema.String,
    linkResourceURI: Schema.String,
    linkType: Schema.String,
    needed: Schema.Boolean,
    edited: Schema.Boolean,
    size: Schema.Finite,
    date: Schema.String,
    parent: Specifier.Reference,
} satisfies Properties<indesign.Link>) {}
class Page extends Schema.TaggedClass<Page, { readonly brand: unique symbol }>()('Page', {
    documentOffset: Schema.Int,
    side: Schema.String,
    extent: Extent,
    parent: Specifier.Reference,
    appliedMaster: Schema.OptionFromOptionalKey(Specifier.Reference),
    appliedSection: Specifier.Reference,
    marginPreferences: Schema.Struct({ top: Schema.Finite, bottom: Schema.Finite, left: Schema.Finite, right: Schema.Finite, columnsPositions: Schema.Array(Schema.Finite) } satisfies Properties<indesign.MarginPreference>),
    pageItems: Collection,
    masterPageItems: Collection.Count,
} satisfies Properties<indesign.Page, 'extent'>) {}
const spreadFields = {
    index: Schema.Int,
    showMasterItems: Schema.Boolean,
    appliedMaster: Schema.OptionFromOptionalKey(Specifier.Reference),
    pages: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Page.fields, ['side', 'extent'])))),
    pageItems: Collection,
} satisfies Properties<indesign.Spread | indesign.MasterSpread>;
class Spread extends Schema.TaggedClass<Spread, { readonly brand: unique symbol }>()('Spread', { ...spreadFields, allowPageShuffle: Schema.Boolean } satisfies Properties<indesign.Spread>) {}
class MasterSpread extends Schema.TaggedClass<MasterSpread, { readonly brand: unique symbol }>()('MasterSpread', { ...spreadFields, namePrefix: Schema.String, baseName: Schema.String } satisfies Properties<indesign.MasterSpread>) {}
const ParagraphAttributes = {
    nestedGrepStyles: Schema.Array(Schema.Struct({ grepExpression: Schema.String, appliedCharacterStyle: Specifier.Reference } satisfies Properties<indesign.NestedGrepStyle>)),
    nestedStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Specifier.Reference, delimiter: Schema.Json, repetition: Schema.Int, inclusive: Schema.Boolean } satisfies Properties<indesign.NestedStyle>)),
    nestedLineStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Specifier.Reference, lineCount: Schema.Int, repeatLast: Schema.Int } satisfies Properties<indesign.NestedLineStyle>)),
    tabList: Schema.Array(Schema.Struct({ position: Schema.Finite, alignment: Schema.String, leader: Schema.String, alignmentCharacter: Schema.String } satisfies Properties<indesign.TabStop>)),
    bulletsAndNumberingListType: Schema.String,
    numberingLevel: Schema.Int,
    bulletChar: Schema.Struct({ characterValue: Schema.Int } satisfies Properties<indesign.Bullet>),
    numberingFormat: Schema.Json,
    settings: TextSettings.Settings,
} satisfies Properties<indesign.ParagraphStyle | indesign.Text | indesign.TextDefault, 'settings'>;
class Document extends Schema.TaggedClass<Document, { readonly brand: unique symbol }>()('Document', {
    saved: Schema.Boolean,
    modified: Schema.Boolean,
    fullName: Schema.OptionFromOptionalKey(Schema.String),
    windows: Schema.Array(Specifier.Reference),
    documentPreferences: Schema.Struct({ intent: Schema.String, facingPages: Schema.Boolean, pageWidth: Schema.Finite, pageHeight: Schema.Finite } satisfies Properties<indesign.DocumentPreference>),
    viewPreferences: Schema.Struct({ horizontalMeasurementUnits: Schema.String, verticalMeasurementUnits: Schema.String, rulerOrigin: Schema.String } satisfies Properties<indesign.ViewPreference>),
    pages: Collection,
    spreads: Collection,
    masterSpreads: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ pages: Collection } satisfies Properties<indesign.MasterSpread>))),
    sections: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ pageStart: Specifier.Reference, length: Schema.Int, pageNumberStart: Schema.Int, continueNumbering: Schema.Boolean } satisfies Properties<indesign.Section>))),
    layers: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Layer.fields, ['visible', 'locked', 'printable'])))),
    stories: Collection,
    overset: Schema.Array(Schema.String),
    links: Schema.Record(Schema.String, Schema.Int),
    fonts: Schema.Array(Schema.Struct({ name: Schema.String, status: Schema.String } satisfies Properties<indesign.Font>)),
    swatches: Schema.Array(Specifier.Reference),
    placeGuns: Schema.Struct({ loaded: Schema.Boolean, pageItems: Collection } satisfies Properties<indesign.PlaceGun>),
    ...Struct.Record(['allParagraphStyles', 'allCharacterStyles', 'allObjectStyles', 'allTableStyles', 'allCellStyles'] satisfies readonly (keyof indesign.Document)[], Collection.Count),
    preflightOptions: Schema.Struct({
        ...Struct.Record(['preflightOff', 'preflightIncludeObjectsOnPasteboard', 'preflightIncludeNonprintingObjects'] satisfies readonly (keyof indesign.PreflightOption)[], Schema.Boolean),
        ...Struct.Record(['preflightProfilePolicy', 'preflightScope', 'preflightWhichLayers'] satisfies readonly (keyof indesign.PreflightOption)[], Schema.String),
        preflightWorkingProfile: Schema.Union([Schema.String, Specifier.Reference]),
    } satisfies Properties<indesign.PreflightOption>),
    activeProcess: Schema.OptionFromOptionalKey(Specifier.Reference),
    textDefaults: Schema.Struct(ParagraphAttributes),
} satisfies Properties<indesign.Document, 'overset'>) {}

// --- [SWATCHES]

const swatchFields = { parentColorGroup: Schema.OptionFromOptionalKey(Specifier.Reference) } satisfies Properties<indesign.AnySwatch>;
class Swatch extends Schema.TaggedClass<Swatch, { readonly brand: unique symbol }>()('Swatch', swatchFields) {}
class Color extends Schema.TaggedClass<Color, { readonly brand: unique symbol }>()('Color', { ...swatchFields, model: Schema.String, space: Schema.String, colorValue: Schema.Array(Schema.Finite) } satisfies Properties<indesign.Color>) {}
class Tint extends Schema.TaggedClass<Tint, { readonly brand: unique symbol }>()('Tint', { ...swatchFields, baseColor: Specifier.Reference, tintValue: Schema.Finite } satisfies Properties<indesign.Tint>) {}
class Gradient extends Schema.TaggedClass<Gradient, { readonly brand: unique symbol }>()('Gradient', {
    ...swatchFields,
    type: Schema.String,
    gradientStops: Schema.Array(Schema.Struct({ stopColor: Specifier.Reference, location: Schema.Finite, midpoint: Schema.Finite } satisfies Properties<indesign.GradientStop>)),
} satisfies Properties<indesign.Gradient>) {}
class MixedInk extends Schema.TaggedClass<MixedInk, { readonly brand: unique symbol }>()('MixedInk', { ...swatchFields, baseColor: Specifier.Reference, inkPercentages: Schema.Array(Schema.Finite) } satisfies Properties<indesign.MixedInk>) {}
class MixedInkGroup extends Schema.TaggedClass<MixedInkGroup, { readonly brand: unique symbol }>()('MixedInkGroup', swatchFields) {}

// --- [STYLES]

const styleFields = {
    group: Schema.Array(Schema.String),
    basedOn: Schema.Array(Specifier.Reference),
    differing: Schema.JsonObject,
} satisfies Properties<indesign.ParagraphStyle | indesign.CharacterStyle | indesign.ObjectStyle | indesign.TableStyle | indesign.CellStyle, 'group' | 'differing'>;
class ParagraphStyle extends Schema.TaggedClass<ParagraphStyle, { readonly brand: unique symbol }>()('ParagraphStyle', { ...styleFields, nextStyle: Specifier.Reference, ...ParagraphAttributes } satisfies Properties<indesign.ParagraphStyle, 'group' | 'differing'>) {}
class CharacterStyle extends Schema.TaggedClass<CharacterStyle, { readonly brand: unique symbol }>()('CharacterStyle', styleFields) {}
class ObjectStyle extends Schema.TaggedClass<ObjectStyle, { readonly brand: unique symbol }>()('ObjectStyle', styleFields) {}
class TableStyle extends Schema.TaggedClass<TableStyle, { readonly brand: unique symbol }>()('TableStyle', styleFields) {}
class CellStyle extends Schema.TaggedClass<CellStyle, { readonly brand: unique symbol }>()('CellStyle', styleFields) {}

// --- [TEXT]

class Story extends Schema.TaggedClass<Story, { readonly brand: unique symbol }>()('Story', {
    length: Schema.Int,
    overflows: Schema.Boolean,
    overset: Schema.Int,
    textContainers: Schema.Array(
        Specifier.Reference.mapFields(
            Struct.assign({
                parentPage: Schema.OptionFromOptionalKey(Specifier.Reference),
                textFramePreferences: Schema.OptionFromOptionalKey(Schema.Struct({ textColumnCount: Schema.Int } satisfies Properties<indesign.TextFramePreference>)),
                overflows: Schema.Boolean,
                characters: Collection,
            } satisfies Properties<indesign.TextFrame>),
        ),
    ),
    styles: Schema.Array(Schema.String),
} satisfies Properties<indesign.Story, 'overset' | 'styles'>) {}
class Font extends Schema.TaggedClass<Font, { readonly brand: unique symbol }>()(
    'Font',
    Specifier.Reference.mapFields(
        Struct.assign({
            fontFamily: Schema.String,
            status: Schema.String,
            uses: Schema.Array(Schema.String),
            installed: Schema.OptionFromOptionalKey(
                Schema.Struct({
                    ...Struct.Record(['fontStyleName', 'postscriptName', 'fullName', 'version', 'fontType'] satisfies readonly (keyof indesign.Font)[], Schema.String),
                    location: Schema.String,
                    styles: Schema.Array(Schema.String),
                    axes: Schema.Struct({ name: Schema.String, value: Schema.Finite }).pipe(Schema.Array, Schema.OptionFromOptionalKey),
                    features: Schema.Array(Schema.String),
                    ...Struct.Record(['allowOutlines', 'allowPDFEmbedding', 'allowEditableEmbedding', 'restrictedPrinting'] satisfies readonly (keyof indesign.Font)[], Schema.Boolean),
                } satisfies Properties<indesign.Font, 'styles' | 'axes' | 'features'>),
            ),
        } satisfies Properties<indesign.Font, 'uses' | 'installed'>),
    ),
) {}
class Text extends Schema.TaggedClass<Text, { readonly brand: unique symbol }>()('Text', {
    parentStory: Specifier.Reference,
    contents: Schema.Json,
    length: Schema.Int,
    appliedParagraphStyle: Specifier.Reference,
    appliedCharacterStyle: Specifier.Reference,
    overrides: Schema.Struct(Struct.Record(['paragraph', 'character'], Schema.Boolean)),
    textStyleRanges: Collection,
    runs: Schema.Array(
        Specifier.Reference.mapFields(
            Struct.assign({
                contents: Schema.Json,
                length: Schema.Int,
                appliedCharacterStyle: Specifier.Reference,
                appliedFont: Specifier.Reference,
                pointSize: Schema.Finite,
                designAxes: Schema.Result(Schema.Array(Schema.Finite), Schema.Defect()),
                opentypeFeatures: Schema.Array(Schema.Json),
                kerningValue: Schema.OptionFromOptionalKey(Schema.Finite),
                appliedConditions: Schema.Array(Specifier.Reference),
                rubyFlag: Schema.Boolean,
                rubyString: Schema.String,
                settings: TextSettings.Settings,
                differing: Schema.JsonObject,
            } satisfies Properties<indesign.TextStyleRange, 'settings' | 'differing'>),
        ),
    ),
    ...ParagraphAttributes,
} satisfies Properties<indesign.Text, 'overrides' | 'runs'>) {}

// --- [VIEWS]

class Slice extends Schema.Class<Slice, { readonly brand: unique symbol }>('Slice')({
    offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
    limit: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
}) {
    static readonly Every = Slice.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));

    of<A>(items: readonly A[]): readonly A[] {
        return items.slice(this.offset, this.limit.pipe(Option.map(Number.sum(this.offset)), Option.getOrUndefined));
    }
}
class Application extends Schema.TaggedClass<Application, { readonly brand: unique symbol }>()('Application', {
    version: Schema.String,
    toolBoxTools: Schema.Struct({ currentTool: Schema.String, currentToolName: Schema.String, currentToolHint: Schema.String, tools: Schema.Array(Schema.String) } satisfies Properties<indesign.ToolBox, 'tools'>),
    panels: Schema.Array(Schema.String),
    documents: Schema.Array(Specifier.Reference.mapFields(Struct.assign(Struct.pick(Document.fields, ['saved', 'modified', 'fullName', 'windows'])))),
    current: Schema.OptionFromOptionalKey(
        Schema.Struct({
            document: Schema.String,
            window: Schema.OptionFromOptionalKey(Schema.String),
            selection: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ contents: Schema.OptionFromOptionalKey(Schema.Json), parentStory: Schema.OptionFromOptionalKey(Specifier.Reference), overrides: Schema.OptionFromOptionalKey(Text.fields.overrides) }))),
            overset: Document.fields.overset,
            undo: Schema.Struct({ mode: Schema.String, name: Schema.String, history: Schema.Array(Schema.String) }),
        }),
    ),
} satisfies Properties<indesign.Application, 'current'>) {}
const Readings = Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Result(Schema.Json, Schema.Defect()) }));
const View = Schema.Union([Application, Document, Page, Spread, MasterSpread, Layer, Link, Story, Text, Font, ParagraphStyle, CharacterStyle, ObjectStyle, TableStyle, CellStyle, Swatch, Color, Tint, Gradient, MixedInk, MixedInkGroup, preflight.PreflightProcess]).pipe(Schema.toTaggedUnion('_tag'));
class ObjectView extends Schema.Opaque<ObjectView>()(Schema.TaggedStruct('Object', { ...Specifier.Reference.fields, view: Schema.OptionFromOptionalKey(View), fields: Readings, collections: Schema.Array(Collection.mapFields(Struct.assign({ name: Schema.String }))) })) {
    static readonly View = View;
    static readonly Readings = Readings;
}
class Items extends Schema.Opaque<Items>()(Schema.TaggedStruct('Items', { specifier: Schema.String, total: Schema.Int, items: Schema.Array(Specifier.Reference.mapFields(Struct.assign({ fields: Readings }))) })) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Application, CellStyle, CharacterStyle, Color, Document, Extent, Font, Gradient, Items, Layer, Link, MasterSpread, MixedInk, MixedInkGroup, ObjectStyle, ObjectView, Page, ParagraphStyle, Slice, Spread, Story, Swatch, TableStyle, Text, Tint };
