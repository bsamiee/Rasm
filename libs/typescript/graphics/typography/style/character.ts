import { Digits } from '@rasm/format/digits';
import { Array, Effect, Function, Number, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { Tag } from '#/font/tag';
import { initial } from '#/style/initial';
import { Direction } from '#/text/direction';

// --- [TYPES] ---------------------------------------------------------------------------

type Features = Record.ReadonlyRecord<string, number>;
interface Keywords extends Struct.Lambda {
    <T extends { readonly normal: Features }>(table: T): Schema.withConstructorDefault<Schema.Literals<Array<keyof T & string>>>;
    readonly '~lambda.out': Schema.withConstructorDefault<Schema.Literals<Array<keyof this['~lambda.in'] & string>>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SLANTS = { clockwise: 1, counterclockwise: -1 } as const;
const OBLIQUE = 14;
const KEYWORDS = {
    kerning: { metrics: {}, optical: {}, none: { kern: 0, vkrn: 0 } },
    caps: { normal: {}, 'small-caps': { smcp: 1 }, 'all-small-caps': { c2sc: 1, smcp: 1 }, 'petite-caps': { pcap: 1 }, 'all-petite-caps': { c2pc: 1, pcap: 1 }, unicase: { unic: 1 }, 'titling-caps': { titl: 1 } },
    position: { normal: {}, sub: { subs: 1 }, super: { sups: 1 } },
} as const;
const LIGATURES = {
    common: { normal: {}, 'common-ligatures': { liga: 1, clig: 1 }, 'no-common-ligatures': { liga: 0, clig: 0 } },
    discretionary: { normal: {}, 'discretionary-ligatures': { dlig: 1 }, 'no-discretionary-ligatures': { dlig: 0 } },
    historical: { normal: {}, 'historical-ligatures': { hlig: 1 }, 'no-historical-ligatures': { hlig: 0 } },
    contextual: { normal: {}, contextual: { calt: 1 }, 'no-contextual': { calt: 0 } },
} as const;
const NUMERIC = {
    figures: { normal: {}, 'lining-nums': { lnum: 1 }, 'oldstyle-nums': { onum: 1 } },
    spacing: { normal: {}, 'proportional-nums': { pnum: 1 }, 'tabular-nums': { tnum: 1 } },
    fractions: { normal: {}, 'diagonal-fractions': { frac: 1 }, 'stacked-fractions': { afrc: 1 } },
    ordinal: { normal: {}, ordinal: { ordn: 1 } },
    zero: { normal: {}, 'slashed-zero': { zero: 1 } },
} as const;
const EAST_ASIAN = {
    variant: { normal: {}, jis78: { jp78: 1 }, jis83: { jp83: 1 }, jis90: { jp90: 1 }, jis04: { jp04: 1 }, simplified: { smpl: 1 }, traditional: { trad: 1 } },
    width: { normal: {}, 'full-width': { fwid: 1 }, 'proportional-width': { pwid: 1 } },
    ruby: { normal: {}, ruby: { ruby: 1 } },
} as const;
const ALTERNATES = { keywords: { historical: { normal: {}, 'historical-forms': { hist: 1 } } }, indexed: { stylistic: ['salt'], swash: ['swsh', 'cswh'], ornaments: ['ornm'], annotation: ['nalt'] } } as const;
const OPTIONAL = Record.fromIterableWith(
    Record.values(LIGATURES).flatMap((group: Record.ReadonlyRecord<string, Features>) => Record.values(group).flatMap(Struct.keys)),
    (tag) => [tag, 0] as const,
);

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Language = Schema.String.pipe(
    Schema.decodeTo(
        Schema.String.check(Schema.makeFilter((tag: string) => Result.match(canonical(tag), { onFailure: () => false, onSuccess: (form) => form === tag }), { expected: 'a canonical BCP 47 language tag' })),
        SchemaTransformation.transform({ decode: (tag) => Result.getOrElse(canonical(tag), () => tag), encode: Function.identity }),
    ),
);
const Leading = Schema.TaggedUnion({
    Normal: {},
    Auto: { ratio: Positive.annotate({ description: 'Line height over the size, CSS line-height <number>' }) },
    Fixed: { length: Positive.annotate({ description: 'Line height in output units, CSS line-height <length>' }) },
    Extents: { ratio: Positive.annotate({ description: 'Ratio over prior line descent plus current line ascent, marks included' }).pipe(initial(Effect.succeed(1))) },
}).annotate({ description: 'Normal takes the face ascender, descender, and line gap' });
const Marks = Schema.Struct({
    x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    y: Schema.Finite.annotate({ description: 'Em away from base, down for marks below base' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
});
const Kerning = Schema.Literals(Struct.keys(KEYWORDS.kerning)).annotate({ description: 'CSS font-kerning: metrics applies the face kerning, optical fits pairs by their outlines' });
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
            .pipe(initial(Effect.succeed(OBLIQUE))),
    },
}).annotate({ description: 'CSS font-style: Italic selects italic faces, then oblique faces of its slant, Oblique selects faces nearest its angle' });
const Allowance = Schema.Literals(['auto', 'none']);
const Synthesis = Schema.Struct({
    ...Struct.Record(['weight', 'smallCaps', 'position'], Allowance.pipe(Schema.withConstructorDefault(Effect.succeed('auto')))),
    style: Schema.Literals([...Allowance.literals, 'oblique-only'])
        .annotate({ description: 'oblique-only synthesizes an oblique face for an oblique style alone, never in place of italic' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('auto'))),
}).annotate({ description: 'CSS font-synthesis: whether matching may synthesize bold, slanted, small-cap, and sub- or superscript forms the family lacks' });
const SmallCapScale = Positive.annotate({ description: 'Size of synthesized small capitals over the size: InDesign Small Cap, 0.7 as Chrome' });
const SizeAdjust = Schema.Struct({
    metric: Schema.Literals(['ex-height', 'cap-height', 'ch-width', 'ic-width', 'ic-height'])
        .annotate({ description: 'Metric the adjusted size sets to value times size' })
        .pipe(initial(Effect.succeed('ex-height'))),
    value: Schema.TaggedUnion({ FromFont: {}, Number: { ratio: NonNegative } }).annotate({ description: 'FromFont takes the metric ratio of the first available face' }),
}).annotate({ description: 'CSS font-size-adjust' });
const keywords = Struct.lambda<Keywords>((table) => Schema.Literals(Struct.keys(table)).pipe(Schema.withConstructorDefault(Effect.succeed('normal' as const))));
const Index = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 99 }));
const Caps = keywords(KEYWORDS.caps).annotate({ description: 'CSS font-variant-caps' });
const Position = keywords(KEYWORDS.position).annotate({ description: 'CSS font-variant-position' });
const Ligatures = Schema.Struct(Struct.map(LIGATURES, keywords)).annotate({ description: 'CSS font-variant-ligatures, every group at its no- keyword for none' });
const Numeric = Schema.Struct(Struct.map(NUMERIC, keywords)).annotate({ description: 'CSS font-variant-numeric' });
const EastAsian = Schema.Struct(Struct.map(EAST_ASIAN, keywords)).annotate({ description: 'CSS font-variant-east-asian' });
const Alternates = Schema.Struct({
    ...Struct.map(ALTERNATES.keywords, keywords),
    ...Struct.Record(Struct.keys(ALTERNATES.indexed), Schema.OptionFromOptionalKey(Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    styleset: Schema.Array(Index).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    characterVariant: Schema.Array(Schema.Struct({ variant: Index, value: Schema.Natural.pipe(initial(Effect.succeed(1))) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
}).annotate({ description: 'CSS font-variant-alternates, each @font-feature-values name resolved to its feature index' });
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
            .pipe(initial(Effect.succeed(2))),
    },
}).annotate({ description: 'CSS text-combine-upright in vertical lines' });
const SpacingTrim = Schema.TaggedUnion({
    Positions: {
        start: Schema.Literals(['trim-start', 'space-start', 'space-first'])
            .annotate({ description: 'Fullwidth opening punctuation starting a line, space-first spacing it on the first line and after a forced break alone' })
            .pipe(initial(Effect.succeed('trim-start'))),
        adjacent: Schema.Literals(['trim-adjacent', 'space-adjacent'])
            .annotate({ description: 'Fullwidth punctuation inside a line, trim-adjacent collapsing the blank between adjacent punctuation' })
            .pipe(initial(Effect.succeed('trim-adjacent'))),
        end: Schema.Literals(['trim-end', 'space-end', 'allow-end'])
            .annotate({ description: 'Fullwidth closing punctuation ending a line, allow-end trimming it only where the line does not fit otherwise' })
            .pipe(initial(Effect.succeed('allow-end'))),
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
            .pipe(initial(Effect.succeed(['ideograph-alpha', 'ideograph-numeric'] as const))),
        existing: Schema.Literals(['insert', 'replace'])
            .annotate({ description: 'replace also spaces a boundary holding one U+0020, removing that space' })
            .pipe(initial(Effect.succeed('insert'))),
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
        smallCapScale: SmallCapScale,
        sizeAdjust: Schema.OptionFromNullOr(SizeAdjust),
        emoji: Emoji,
        caps: Caps,
        position: Position,
        ligatures: Ligatures.mapFields(Struct.map(Schema.optionalKey)),
        numeric: Numeric.mapFields(Struct.map(Schema.optionalKey)),
        alternates: Alternates.mapFields((fields) => Struct.map({ ...fields, ...Struct.Record(Struct.keys(ALTERNATES.indexed), Schema.OptionFromNullOr(Schema.Natural)) }, Schema.optionalKey)),
        eastAsian: EastAsian.mapFields(Struct.map(Schema.optionalKey)),
        variations: Schema.Record(Tag, Schema.NullOr(Schema.Finite)),
        opticalSizing: OpticalSizing,
        leading: Leading,
        features: Schema.Record(Tag, Schema.NullOr(Schema.Natural)),
        numberingSystem: Schema.OptionFromNullOr(Digits.System),
        marks: Marks.mapFields(Struct.map(Schema.optionalKey)),
        tracking: Schema.Finite,
        wordSpacing: Schema.Finite,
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
    smallCapScale: SmallCapScale.pipe(Schema.withConstructorDefault(Effect.succeed(0.7))),
    sizeAdjust: Schema.OptionFromOptionalKey(SizeAdjust).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    emoji: Emoji.pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    caps: Caps,
    position: Position,
    ligatures: Ligatures.pipe(Schema.withConstructorDefault(Effect.succeed(Ligatures.make({})))),
    numeric: Numeric.pipe(Schema.withConstructorDefault(Effect.succeed(Numeric.make({})))),
    alternates: Alternates.pipe(Schema.withConstructorDefault(Effect.succeed(Alternates.make({})))),
    eastAsian: EastAsian.pipe(Schema.withConstructorDefault(Effect.succeed(EastAsian.make({})))),
    variations: Schema.Record(Tag, Schema.Finite)
        .annotate({ description: 'CSS font-variation-settings, axis values applied over the ones weight, width, slope, and optical sizing set' })
        .pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    opticalSizing: OpticalSizing.pipe(Schema.withConstructorDefault(Effect.succeed('auto'))),
    leading: Leading.pipe(Schema.withConstructorDefault(Effect.succeed(Leading.cases.Normal.make({})))),
    features: Schema.Record(Tag, Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    numberingSystem: Schema.OptionFromOptionalKey(Digits.System).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    marks: Marks.pipe(Schema.withConstructorDefault(Effect.succeed(Marks.make({})))),
    tracking: Schema.Finite.annotate({ description: 'CSS letter-spacing: em added after each typographic character unit, none between letters of a cursive script' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    wordSpacing: Schema.Finite.annotate({ description: 'CSS word-spacing: em added after each word-separator character' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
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
    static readonly separators: ReadonlySet<number> = new Set([0x20, 0xa0, 0x13_61, 0x1_01_00, 0x1_01_01, 0x1_03_9f, 0x1_09_1f]);
    static readonly merge = (style: CharacterStyle, change: Partial) =>
        CharacterStyle.makeEffect({
            ...style,
            ...Struct.evolve(change, {
                synthesis: (synthesis) => ({ ...style.synthesis, ...synthesis }),
                ligatures: (ligatures) => ({ ...style.ligatures, ...ligatures }),
                numeric: (numeric) => ({ ...style.numeric, ...numeric }),
                alternates: (alternates) => ({ ...style.alternates, ...alternates }),
                eastAsian: (eastAsian) => ({ ...style.eastAsian, ...eastAsian }),
                variations: (variations) => Record.filter({ ...style.variations, ...variations }, Predicate.isNotNull),
                marks: (marks) => ({ ...style.marks, ...marks }),
                features: (features) => Record.filter({ ...style.features, ...features }, Predicate.isNotNull),
                transform: (transform) => ({ ...style.transform, ...transform }),
                autospace: (autospace) => ({ ...style.autospace, ...autospace }),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    resolveFeatures(spaced: boolean): Features {
        return Record.fromEntries([
            ...choose(KEYWORDS, this),
            ...choose(LIGATURES, this.ligatures),
            ...choose(NUMERIC, this.numeric),
            ...choose(EAST_ASIAN, this.eastAsian),
            ...choose(ALTERNATES.keywords, this.alternates),
            ...Record.toEntries(ALTERNATES.indexed).flatMap(([field, tags]) => Option.toArray(this.alternates[field]).flatMap((index) => tags.map((tag) => [tag, index] as const))),
            ...this.alternates.styleset.map((set) => [`ss${String(set).padStart(2, '0')}`, 1] as const),
            ...this.alternates.characterVariant.map(({ variant, value }) => [`cv${String(variant).padStart(2, '0')}`, value] as const),
            ...(spaced ? Record.toEntries(OPTIONAL) : []),
            ...Record.toEntries(this.features),
        ]);
    }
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
            Fixed: Struct.get('length'),
            Extents: ({ ratio }) => (ink.ascent + ink.descent) * ratio,
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canonical = (tag: string) => Result.try(() => new Intl.Locale(tag).toString());
const choose = <T extends { readonly [K in keyof T]: { readonly [W in keyof T[K]]: Features } }>(tables: T, chosen: { readonly [K in keyof T]: keyof T[K] }) => Struct.keys(tables).flatMap(<K extends keyof T & string>(key: K) => Record.toEntries<string, number>(tables[key][chosen[key]]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterStyle };
