import { Reference } from '@rasm/object-model/specifier';
import { FontSource } from '@rasm/typography/font/source';
import { TextStyle } from '@rasm/typography/style/text';
import type indesign from 'adobe:indesign';
import { Schema, Struct } from 'effect';
import { Collection, type FieldName, type Fields } from '#/scripting/records.shared';

// --- [MODELS] --------------------------------------------------------------------------

// --- [ATTRIBUTES]

const ParagraphAttributes = {
    nestedGrepStyles: Schema.Array(Schema.Struct({ grepExpression: Schema.String, appliedCharacterStyle: Reference } satisfies Fields<indesign.NestedGrepStyle>)),
    nestedStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Reference, delimiter: Schema.Json, repetition: Schema.Int, inclusive: Schema.Boolean } satisfies Fields<indesign.NestedStyle>)),
    nestedLineStyles: Schema.Array(Schema.Struct({ appliedCharacterStyle: Reference, lineCount: Schema.Int, repeatLast: Schema.Int } satisfies Fields<indesign.NestedLineStyle>)),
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
        Reference.mapFields(
            Struct.assign({
                parentPage: Schema.OptionFromOptionalKey(Reference),
                textFramePreferences: Schema.OptionFromOptionalKey(Schema.Struct({ textColumnCount: Schema.Int } satisfies Fields<indesign.TextFramePreference>)),
                overflows: Schema.Boolean,
                characters: Collection,
            } satisfies Fields<indesign.TextFrame>),
        ),
    ),
    styles: Schema.Array(Schema.String),
} satisfies Fields<indesign.Story, 'overset' | 'styles'>) {}
class Text extends Schema.TaggedClass<Text, { readonly brand: unique symbol }>()('Text', {
    parentStory: Reference,
    contents: Schema.Json,
    length: Schema.Int,
    appliedParagraphStyle: Reference,
    appliedCharacterStyle: Reference,
    overrides: Schema.Struct(Struct.Record(['paragraph', 'character'], Schema.Boolean)),
    textStyleRanges: Collection,
    runs: Schema.Array(
        Reference.mapFields(
            Struct.assign({
                contents: Schema.Json,
                length: Schema.Int,
                appliedCharacterStyle: Reference,
                appliedFont: Reference,
                pointSize: Schema.Finite,
                designAxes: Schema.Result(Schema.Array(Schema.Finite), Schema.Defect()),
                opentypeFeatures: Schema.Array(Schema.Json),
                kerningValue: Schema.OptionFromOptionalKey(Schema.Finite),
                appliedConditions: Schema.Array(Reference),
                rubyFlag: Schema.Boolean,
                rubyString: Schema.String,
                settings: TextStyle,
                differing: Schema.JsonObject,
            } satisfies Fields<indesign.TextStyleRange, 'settings' | 'differing'>),
        ),
    ),
    ...ParagraphAttributes,
} satisfies Fields<indesign.Text, 'overrides' | 'runs'>) {}
const StyleRuns = Reference.mapFields(
    Struct.assign({
        start: Schema.Int.annotate({ description: 'Target offset in container text' }),
        length: Schema.Int.annotate({ description: 'Target length' }),
        runs: Schema.Array(
            Schema.Struct({
                text: Schema.String.annotate({ description: 'Contents, one line feed per special character' }),
                font: Schema.String.annotate({ description: 'Applied font name' }),
                axes: Schema.Array(Schema.Finite).annotate({ description: 'Design axis values in fvar order, empty for static faces' }),
                pointSize: Schema.Finite.check(Schema.isGreaterThan(0)),
                settings: TextStyle.annotate({ description: 'Typesetting of the range, its direction the paragraph direction' }),
            }),
        ).annotate({ description: 'Style ranges of container text in order, one empty range of text defaults' }),
    }),
).annotate({ description: 'Container holding target text or text defaults, with its style ranges' });

// --- [KERNING]

const Run = Schema.Struct({ index: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Insertion point index in target before run' }), length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)).annotate({ description: 'Character count of run' }) });
const KernRow = Run.mapFields(
    Struct.assign({
        kerning: Schema.Finite.annotate({ description: 'Em of the character size ahead of the run at the gap before it, in place of the face metrics kerning there, negative tightens, unwritten where no insertion point kerns that gap' }),
        baselineShift: Schema.Finite.annotate({ description: 'Em of run point size, up positive, 0 writes none' }),
    }),
);
const KerningDeltas = Schema.Struct({
    kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to the kerning of the gap after the text, negative tightens' })),
    tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em, negative tightens' })),
    baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of each style run point size, up positive' })),
    marks: Schema.optionalKey(TextStyle.fields.marks.schema),
})
    .check(Schema.isMinProperties(1))
    .annotate({ description: 'Added to each style run value' });

// --- [FONTS]

class Font extends Schema.TaggedClass<Font, { readonly brand: unique symbol }>()(
    'Font',
    Reference.mapFields(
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
const FontFile = FontSource.mapFields(Struct.omit(['data'])).mapFields(Struct.assign({ file: Schema.String.annotate({ description: 'Installed face file, or subset written to the requested file' }) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Font, FontFile, KerningDeltas, KernRow, ParagraphAttributes, Run, Story, StyleRuns, Text };
