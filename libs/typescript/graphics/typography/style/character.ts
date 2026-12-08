import { Digits } from '@rasm/format/digits';
import { Array, Effect, Number, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { Tag } from '#/font/tag';
import { Direction } from '#/text/direction';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SLANTS = { clockwise: 1, counterclockwise: -1 } as const;
const OBLIQUE = 14;

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Language = Schema.String.check(Schema.makeFilter((tag: string) => Result.isSuccess(Result.try(() => Intl.getCanonicalLocales(tag))), { expected: 'a BCP 47 language tag' })).pipe(
    Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: (tag) => Intl.getCanonicalLocales(tag)[0] ?? tag, encode: (tag) => tag })),
);
const Leading = Schema.TaggedUnion({
    Normal: {},
    Auto: { ratio: Positive.annotate({ description: 'Line height over the largest size on the line' }) },
    Fixed: { em: Positive.annotate({ description: 'Baseline to baseline distance in em of size' }) },
    Extents: { ratio: Positive.annotate({ description: 'Ratio over prior line descent plus current line ascent, marks included' }).pipe(Schema.withConstructorDefault(Effect.succeed(1))) },
}).annotate({ description: 'Normal takes the face ascender, descender, and line gap' });
const Marks = Schema.Struct({
    x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    y: Schema.Finite.annotate({ description: 'Em away from base, down for marks below base' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
});
const Kerning = Schema.Literals(['metrics', 'optical', 'none']).annotate({ description: 'metrics applies the face kerning, optical fits pairs by their outlines' });
const Weight = Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1000 })).annotate({ description: 'CSS font-weight, 400 normal and 700 bold' });
const Width = NonNegative.annotate({ description: 'CSS font-width in percent of the normal face width' });
const Slope = Schema.TaggedUnion({
    Normal: {},
    Italic: {
        slant: Schema.OptionFromOptionalKey(Schema.Literals(Struct.keys(SLANTS)).annotate({ description: 'Slant sign of the italic face, CSS left clockwise and right counterclockwise, either sign when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    },
    Oblique: {
        angle: Schema.Finite.check(Schema.isBetween({ minimum: -90, maximum: 90 }))
            .annotate({ description: 'Degrees of slant, positive clockwise' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(OBLIQUE))),
    },
}).annotate({ description: 'CSS font-style: Italic selects italic faces, then oblique faces of its slant, Oblique selects faces nearest its angle' });
const Allowance = Schema.Literals(['auto', 'none']);
const Synthesis = Schema.Struct({
    ...Struct.Record(['weight', 'smallCaps', 'position'], Allowance.pipe(Schema.withConstructorDefault(Effect.succeed('auto')))),
    style: Schema.Literals([...Allowance.literals, 'oblique-only'])
        .annotate({ description: 'oblique-only synthesizes an oblique face for an oblique style alone, never in place of italic' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('auto'))),
}).annotate({ description: 'CSS font-synthesis: whether matching may synthesize bold, slanted, small-cap, and sub- or superscript forms the family lacks' });
const SizeAdjust = Schema.Struct({
    metric: Schema.Literals(['ex-height', 'cap-height', 'ch-width', 'ic-width', 'ic-height'])
        .annotate({ description: 'Metric the adjusted size sets to value times size' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('ex-height'))),
    value: Schema.TaggedUnion({ FromFont: {}, Number: { ratio: NonNegative } }).annotate({ description: 'FromFont takes the metric ratio of the first available face' }),
}).annotate({ description: 'CSS font-size-adjust' });
const Emoji = Schema.Literals(['normal', 'text', 'emoji', 'unicode']).annotate({ description: 'CSS font-variant-emoji: text and emoji request that presentation, unicode follows each character default' });
const OpticalSizing = Schema.Literals(['auto', 'none']).annotate({ description: 'CSS font-optical-sizing: auto sets the opsz axis from size' });
const Transform = Schema.Struct({
    case: Schema.Literals(['none', 'uppercase', 'lowercase', 'capitalize', 'math-auto'])
        .annotate({ description: 'math-auto sets a text of one character in mathematical italic' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('none'))),
    ...Struct.Record(['fullWidth', 'fullSizeKana'], Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)))),
})
    .check(Schema.makeFilter((transform) => transform.case !== 'math-auto' || !(transform.fullWidth || transform.fullSizeKana), { expected: 'math-auto apart from full-width and full-size-kana' }))
    .annotate({ description: 'CSS text-transform' });
const Orientation = Schema.Literals(['mixed', 'upright', 'sideways']).annotate({ description: 'CSS text-orientation of glyphs in vertical lines' });
const Combine = Schema.TaggedUnion({
    None: {},
    All: {},
    Digits: {
        count: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 4 }))
            .annotate({ description: 'Most consecutive ASCII digits set upright in one em' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(2))),
    },
}).annotate({ description: 'CSS text-combine-upright in vertical lines' });
const SpacingTrim = Schema.TaggedUnion({
    Positions: {
        start: Schema.Literals(['trim-start', 'space-start', 'space-first'])
            .annotate({ description: 'Fullwidth opening punctuation starting a line, space-first spacing it on the first line and after a forced break alone' })
            .pipe(Schema.withConstructorDefault(Effect.succeed('trim-start'))),
        adjacent: Schema.Literals(['trim-adjacent', 'space-adjacent'])
            .annotate({ description: 'Fullwidth punctuation inside a line, trim-adjacent collapsing the blank between adjacent punctuation' })
            .pipe(Schema.withConstructorDefault(Effect.succeed('trim-adjacent'))),
        end: Schema.Literals(['trim-end', 'space-end', 'allow-end'])
            .annotate({ description: 'Fullwidth closing punctuation ending a line, allow-end trimming it only where the line does not fit otherwise' })
            .pipe(Schema.withConstructorDefault(Effect.succeed('allow-end'))),
    },
    TrimAll: {},
    Auto: {},
}).annotate({ description: 'CSS text-spacing-trim: Positions sets fullwidth punctuation per line position, TrimAll sets every fullwidth opening, closing and middle dot half-width, Auto lets the composer choose' });
const Autospacing = Schema.TaggedUnion({
    None: {},
    Spaced: {
        contexts: Schema.NonEmptyArray(Schema.Literals(['ideograph-alpha', 'ideograph-numeric', 'punctuation']))
            .check(Schema.isUnique())
            .annotate({ description: 'Boundaries spaced: ideographs beside letters, ideographs beside numerals, and punctuation as the content language requires' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(['ideograph-alpha', 'ideograph-numeric'] as const))),
        existing: Schema.Literals(['insert', 'replace'])
            .annotate({ description: 'replace also spaces a boundary holding one U+0020, removing that space' })
            .pipe(Schema.withConstructorDefault(Effect.succeed('insert'))),
    },
    Auto: {},
}).annotate({ description: 'CSS text-autospace: None for no-autospace, Auto lets the composer choose' });
const Autospace = Schema.Struct({
    spacing: Autospacing.pipe(Schema.withConstructorDefault(Effect.succeed(Autospacing.cases.Spaced.make({})))),
    size: NonNegative.annotate({ description: 'CSS text-autospace-size in ic of the first available face' }).pipe(Schema.withConstructorDefault(Effect.succeed(0.125))),
});

class Partial extends Schema.Opaque<Partial>()(
    Schema.Struct({
        size: Positive,
        weight: Weight,
        width: Width,
        slope: Slope,
        synthesis: Synthesis.mapFields(Struct.map(Schema.optionalKey)),
        sizeAdjust: Schema.OptionFromNullOr(SizeAdjust),
        emoji: Emoji,
        variations: Schema.Record(Tag, Schema.NullOr(Schema.Finite)),
        opticalSizing: OpticalSizing,
        leading: Leading,
        features: Schema.Record(Tag, Schema.NullOr(Schema.Natural)),
        numberingSystem: Schema.OptionFromNullOr(Digits.System),
        marks: Marks.mapFields(Struct.map(Schema.optionalKey)),
        tracking: Schema.Finite,
        language: Schema.OptionFromNullOr(Language),
        direction: Schema.OptionFromNullOr(Direction.annotate({ description: 'Direction overriding the bidi class of each character, none when null' })),
        kerning: Kerning,
        transform: Transform.mapFields(Struct.map(Schema.optionalKey)),
        orientation: Orientation,
        combine: Combine,
        spacingTrim: SpacingTrim,
        autospace: Autospace.mapFields(Struct.map(Schema.optionalKey)),
    })
        .mapFields(Struct.map(Schema.optionalKey))
        .annotate({ description: 'Absent keys, section fields, feature tags, and variation axes stay unchanged, null unsets' }),
) {}
class CharacterStyle extends Schema.Class<CharacterStyle, { readonly brand: unique symbol }>('CharacterStyle')({
    size: Positive.annotate({ description: 'Output units per em, 1 sets in em' }).pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    weight: Weight.pipe(Schema.withConstructorDefault(Effect.succeed(400))),
    width: Width.pipe(Schema.withConstructorDefault(Effect.succeed(100))),
    slope: Slope.pipe(Schema.withConstructorDefault(Effect.succeed(Slope.cases.Normal.make({})))),
    synthesis: Synthesis.pipe(Schema.withConstructorDefault(Effect.succeed(Synthesis.make({})))),
    sizeAdjust: Schema.OptionFromOptionalKey(SizeAdjust).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    emoji: Emoji.pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    variations: Schema.Record(Tag, Schema.Finite)
        .annotate({ description: 'CSS font-variation-settings, axis values applied over the ones weight, width, slope, and optical sizing set' })
        .pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    opticalSizing: OpticalSizing.pipe(Schema.withConstructorDefault(Effect.succeed('auto'))),
    leading: Leading.pipe(Schema.withConstructorDefault(Effect.succeed(Leading.cases.Normal.make({})))),
    features: Schema.Record(Tag, Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    numberingSystem: Schema.OptionFromOptionalKey(Digits.System).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    marks: Marks.pipe(Schema.withConstructorDefault(Effect.succeed(Marks.make({})))),
    tracking: Schema.Finite.annotate({ description: 'Em added after each typographic character unit outside cursive scripts' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    language: Schema.OptionFromOptionalKey(Language).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    direction: Schema.OptionFromOptionalKey(Direction).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    kerning: Kerning.pipe(Schema.withConstructorDefault(Effect.succeed('metrics'))),
    transform: Transform.pipe(Schema.withConstructorDefault(Effect.succeed(Transform.make({})))),
    orientation: Orientation.pipe(Schema.withConstructorDefault(Effect.succeed('mixed'))),
    combine: Combine.pipe(Schema.withConstructorDefault(Effect.succeed(Combine.cases.None.make({})))),
    spacingTrim: SpacingTrim.pipe(Schema.withConstructorDefault(Effect.succeed(SpacingTrim.cases.Positions.make({ start: 'space-start' })))),
    autospace: Autospace.pipe(Schema.withConstructorDefault(Effect.succeed(Autospace.make({})))),
}) {
    static readonly Partial = Partial;
    static readonly merge = (style: CharacterStyle, change: Partial) =>
        CharacterStyle.makeEffect({
            ...style,
            ...Struct.evolve(change, {
                synthesis: (synthesis) => ({ ...style.synthesis, ...synthesis }),
                variations: (variations) => Record.filter({ ...style.variations, ...variations }, Predicate.isNotNull),
                marks: (marks) => ({ ...style.marks, ...marks }),
                features: (features) => Record.filter({ ...style.features, ...features }, Predicate.isNotNull),
                transform: (transform) => ({ ...style.transform, ...transform }),
                autospace: (autospace) => ({ ...style.autospace, ...autospace }),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    angle() {
        return Slope.match(this.slope, { Normal: () => 0, Italic: ({ slant }) => Option.match(slant, { onNone: () => 1, onSome: (side) => SLANTS[side] }) * OBLIQUE, Oblique: Struct.get('angle') });
    }
    formatDigits(text: string) {
        const [end, pieces] = Array.mapAccum(text, 0, (target, character) => {
            const value = Option.match(this.numberingSystem, { onNone: () => character, onSome: (digits) => digits.format(character) });
            return [target + value.length, { value, offsets: Array.makeBy(character.length, (unit) => target + Number.clamp(value.length - 1, { minimum: 0, maximum: unit })) }] as const;
        });
        const offsets = [...pieces.flatMap(Struct.get('offsets')), end];
        return { text: pieces.map(Struct.get('value')).join(''), offset: (at: number) => offsets[at] ?? at };
    }
    lineHeight(face: { readonly ascender: number; readonly descender: number; readonly lineGap: number }, ink: { readonly ascent: number; readonly descent: number }) {
        return Leading.match(this.leading, {
            Normal: () => (face.ascender - face.descender + face.lineGap) * this.size,
            Auto: ({ ratio }) => ratio * this.size,
            Fixed: ({ em }) => em * this.size,
            Extents: ({ ratio }) => (ink.ascent + ink.descent) * ratio,
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterStyle };
