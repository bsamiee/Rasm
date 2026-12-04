import { Specifier } from '@rasm/object-model/specifier';
import { FontSource } from '@rasm/typography/font/source';
import { TextStyle } from '@rasm/typography/style/text';
import type indesign from 'adobe:indesign';
import { Schema, Struct } from 'effect';
import { Collection, type FieldName, type Fields } from '#/scripting/records.shared';

// --- [MODELS] --------------------------------------------------------------------------

// --- [ATTRIBUTES]

const ParagraphAttributes = {
    nestedGrepStyles: Schema.Array(Schema.Struct({ grepExpression: Schema.String, appliedCharacterStyle: Specifier.Reference } satisfies Fields<indesign.NestedGrepStyle>)),
    nestedStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Specifier.Reference, delimiter: Schema.Json, repetition: Schema.Int, inclusive: Schema.Boolean } satisfies Fields<indesign.NestedStyle>)),
    nestedLineStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Specifier.Reference, lineCount: Schema.Int, repeatLast: Schema.Int } satisfies Fields<indesign.NestedLineStyle>)),
    tabList: Schema.Array(Schema.Struct({ position: Schema.Finite, alignment: Schema.String, leader: Schema.String, alignmentCharacter: Schema.String } satisfies Fields<indesign.TabStop>)),
    bulletsAndNumberingListType: Schema.String,
    numberingLevel: Schema.Int,
    bulletChar: Schema.Struct({ characterValue: Schema.Int } satisfies Fields<indesign.Bullet>),
    numberingFormat: Schema.Json,
    settings: TextStyle,
} satisfies Fields<indesign.ParagraphStyle | indesign.Text | indesign.TextDefault, 'settings'>;

// --- [STORIES]

class Story extends Schema.TaggedClass<Story, { readonly brand: unique symbol }>()('Story', {
    length: Schema.Int,
    overflows: Schema.Boolean,
    overset: Schema.Int,
    textContainers: Schema.Array(
        Specifier.Reference.mapFields(
            Struct.assign({
                parentPage: Schema.OptionFromOptionalKey(Specifier.Reference),
                textFramePreferences: Schema.OptionFromOptionalKey(Schema.Struct({ textColumnCount: Schema.Int } satisfies Fields<indesign.TextFramePreference>)),
                overflows: Schema.Boolean,
                characters: Collection,
            } satisfies Fields<indesign.TextFrame>),
        ),
    ),
    styles: Schema.Array(Schema.String),
} satisfies Fields<indesign.Story, 'overset' | 'styles'>) {}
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
                settings: TextStyle,
                differing: Schema.JsonObject,
            } satisfies Fields<indesign.TextStyleRange, 'settings' | 'differing'>),
        ),
    ),
    ...ParagraphAttributes,
} satisfies Fields<indesign.Text, 'overrides' | 'runs'>) {}
const StyleRuns = Specifier.Reference.mapFields(
    Struct.assign({
        start: Schema.Int,
        length: Schema.Int,
        runs: Schema.Array(
            Schema.Struct({
                text: Schema.String,
                font: Schema.String,
                axes: Schema.Array(Schema.Finite),
                pointSize: Schema.Finite.check(Schema.isGreaterThan(0)),
                settings: TextStyle,
            }),
        ),
    }),
);

// --- [KERNING]

const Run = Schema.Struct({ index: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)) });
const KernRow = Run.mapFields(Struct.assign(Struct.Record(['kerning', 'baselineShift'], Schema.Finite)));
const KerningDeltas = Schema.Struct({
    kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
    tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
    baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
    marks: Schema.optionalKey(TextStyle.fields.marks.schema),
}).check(Schema.isMinProperties(1));

// --- [FONTS]

class Font extends Schema.TaggedClass<Font, { readonly brand: unique symbol }>()(
    'Font',
    Specifier.Reference.mapFields(
        Struct.assign({
            fontFamily: Schema.String,
            status: Schema.String,
            uses: Schema.Array(Schema.String),
            installed: Schema.OptionFromOptionalKey(
                Schema.Struct({
                    ...Struct.Record(['fontStyleName', 'postscriptName', 'fullName', 'version', 'fontType'] satisfies readonly FieldName<indesign.Font>[], Schema.String),
                    location: Schema.String,
                    styles: Schema.Array(Schema.String),
                    axes: Schema.Struct({ name: Schema.String, value: Schema.Finite }).pipe(Schema.Array, Schema.OptionFromOptionalKey),
                    features: Schema.Array(Schema.String),
                    ...Struct.Record(['allowOutlines', 'allowPDFEmbedding', 'allowEditableEmbedding', 'restrictedPrinting'] satisfies readonly FieldName<indesign.Font>[], Schema.Boolean),
                } satisfies Fields<indesign.Font, 'styles' | 'axes' | 'features'>),
            ),
        } satisfies Fields<indesign.Font, 'uses' | 'installed'>),
    ),
) {}
const FontFile = FontSource.mapFields(Struct.omit(['data'])).mapFields(Struct.assign({ file: Schema.String }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Font, FontFile, KerningDeltas, KernRow, ParagraphAttributes, Run, Story, StyleRuns, Text };
