import { Digits } from '@rasm/format/digits';
import { type Array, Effect, Function, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { Tag } from '#/font/tag';
import { TextDirection } from '#/text/direction';
import { withDefault } from '#/with-default';

// --- [VALUES] --------------------------------------------------------------------------

const SLANTS = { clockwise: 1, counterclockwise: -1 } as const;
const OBLIQUE = 14;
const KEYWORDS = { caps: { normal: {}, 'small-caps': { smcp: 1 }, 'all-small-caps': { c2sc: 1, smcp: 1 }, 'petite-caps': { pcap: 1 }, 'all-petite-caps': { c2pc: 1, pcap: 1 }, unicase: { unic: 1 }, 'titling-caps': { titl: 1 } }, position: { normal: {}, sub: { subs: 1 }, super: { sups: 1 } } } as const;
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
const EAST_ASIAN = { variant: { normal: {}, jis78: { jp78: 1 }, jis83: { jp83: 1 }, jis90: { jp90: 1 }, jis04: { jp04: 1 }, simplified: { smpl: 1 }, traditional: { trad: 1 } }, width: { normal: {}, 'full-width': { fwid: 1 }, 'proportional-width': { pwid: 1 } }, ruby: { normal: {}, ruby: { ruby: 1 } } } as const;
const ALTERNATES = { keywords: { historical: { normal: {}, 'historical-forms': { hist: 1 } } }, indexed: { stylistic: ['salt'], swash: ['swsh', 'cswh'], ornaments: ['ornm'], annotation: ['nalt'] } } as const;
const OPTIONAL = Record.fromIterableWith(
    Record.values(LIGATURES).flatMap((group: Record.ReadonlyRecord<string, Features>) => Record.values(group).flatMap(Struct.keys)),
    (tag) => [tag, 0] as const,
);

// --- [TYPES] ---------------------------------------------------------------------------

type Features = Record.ReadonlyRecord<string, number>;
interface Keywords extends Struct.Lambda {
    <T extends { readonly normal: Features }>(table: T): Schema.withConstructorDefault<Schema.Literals<Array<keyof T & string>>>;
    readonly '~lambda.out': Schema.withConstructorDefault<Schema.Literals<Array<keyof this['~lambda.in'] & string>>>;
}

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Language = Schema.String.pipe(
    Schema.decodeTo(
        Schema.String.check(Schema.makeFilter((tag: string) => Result.match(canonical(tag), { onFailure: () => false, onSuccess: (form) => form === tag }), { expected: 'canonical BCP 47 language tag' })),
        SchemaTransformation.transform({ decode: (tag) => Result.getOrElse(canonical(tag), () => tag), encode: Function.identity }),
    ),
);
const Leading = Schema.TaggedUnion({
    Normal: {},
    Auto: { ratio: Positive.annotate({ description: 'Line height over the size, as in CSS line-height <number>' }) },
    Fixed: { length: Positive.annotate({ description: 'Line height in output units, as in CSS line-height <length>' }) },
    Extents: { ratio: Positive.pipe(withDefault(Effect.succeed(1)), Schema.annotateEncoded({ description: 'Ratio over the prior line descent plus the current line ascent, including marks' })) },
}).annotate({ description: 'Normal uses the face ascender, descender, and line gap' });
const Marks = Schema.Struct({ x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))), y: Schema.Finite.annotate({ description: 'Em away from the base, downward for marks below it' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))) });
const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Fit = {
    boundary: Schema.Struct({ slant: Schema.Finite.pipe(withDefault(Effect.succeed(0))), ...Struct.Record(['top', 'bottom'], Schema.OptionFromOptionalKey(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeedNone))) })
        .check(Schema.makeFilter(({ top, bottom }) => !Option.exists(Option.all([top, bottom]), ([upper, lower]) => lower >= upper), { expected: 'bottom < top' }))
        .pipe(withDefault(Effect.succeed({ slant: 0, top: Option.none(), bottom: Option.none() }))),
    gap: Schema.OptionFromOptionalKey(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
};
const Joins = Schema.Struct({
    rows: Schema.Array(Schema.Struct({ side: Schema.Literals(['following', 'preceding']), groups: Schema.Array(Schema.String), ...Fit })).pipe(withDefault(Effect.succeed([]))),
    fallback: Schema.Struct(Fit).pipe(withDefault(Effect.sync(() => Schema.Struct(Fit).make({})))),
    rise: NonNegative.pipe(withDefault(Effect.succeed(0))),
}).annotate({ description: 'Gaps between cursive joins in em. A row applies to joins facing a letter of its ICU joining groups' });
const Kerning = Schema.TaggedUnion({ Metrics: {}, Optical: { joins: Joins.pipe(withDefault(Effect.sync(() => Joins.make({})))), prior: Schema.OptionFromOptionalKey(Schema.Struct({ depth: Unit, scale: Unit, residual: NonNegative })).pipe(Schema.withConstructorDefault(Effect.succeedNone)) }, None: {} });
const Weight = Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1000 }));
const Slope = Schema.TaggedUnion({
    Normal: {},
    Italic: { slant: Schema.OptionFromOptionalKey(Schema.Literals(Struct.keys(SLANTS))).pipe(Schema.withConstructorDefault(Effect.succeedNone)) },
    Oblique: { angle: Schema.Finite.check(Schema.isBetween({ minimum: -90, maximum: 90 })).pipe(withDefault(Effect.succeed(OBLIQUE))) },
});
const Allowance = Schema.Literals(['auto', 'none']);
const Synthesis = Schema.Struct({ ...Struct.Record(['weight', 'smallCaps', 'position'], Allowance.pipe(Schema.withConstructorDefault(Effect.succeed('auto')))), style: Schema.Literals([...Allowance.literals, 'oblique-only']).pipe(Schema.withConstructorDefault(Effect.succeed('auto'))) });
const SizeAdjust = Schema.Struct({ metric: Schema.Literals(['ex-height', 'cap-height', 'ch-width', 'ic-width', 'ic-height']).pipe(withDefault(Effect.succeed('ex-height'))), value: Schema.TaggedUnion({ FromFont: {}, Number: { ratio: NonNegative } }) });
const keywords = Struct.lambda<Keywords>((table) => Schema.Literals(Struct.keys(table)).pipe(Schema.withConstructorDefault(Effect.succeed('normal' as const))));
const Index = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 99 }));
const Caps = keywords(KEYWORDS.caps);
const Position = keywords(KEYWORDS.position);
const Ligatures = Schema.Struct(Struct.map(LIGATURES, keywords));
const Numeric = Schema.Struct(Struct.map(NUMERIC, keywords));
const EastAsian = Schema.Struct(Struct.map(EAST_ASIAN, keywords));
const Alternates = Schema.Struct({
    ...Struct.map(ALTERNATES.keywords, keywords),
    ...Struct.Record(Struct.keys(ALTERNATES.indexed), Schema.OptionFromOptionalKey(Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    styleset: Schema.Array(Index).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    characterVariant: Schema.Array(Schema.Struct({ variant: Index, value: Schema.Natural.pipe(withDefault(Effect.succeed(1))) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
});
const Emoji = Schema.Literals(['normal', 'text', 'emoji', 'unicode']);
const OpticalSizing = Schema.Literals(['auto', 'none']);
const Transform = Schema.Struct({ case: Schema.Literals(['none', 'uppercase', 'lowercase', 'capitalize', 'math-auto']).pipe(Schema.withConstructorDefault(Effect.succeed('none'))), ...Struct.Record(['fullWidth', 'fullSizeKana'], Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)))) }).check(
    Schema.makeFilter(({ case: form, fullWidth, fullSizeKana }) => form !== 'math-auto' || (!fullWidth && !fullSizeKana), { expected: 'math-auto apart from full-width and full-size-kana' }),
);
const Orientation = Schema.Literals(['mixed', 'upright', 'sideways']);
const Combine = Schema.TaggedUnion({ None: {}, All: {}, Digits: { count: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 4 })).pipe(withDefault(Effect.succeed(2))) } });
const SpacingTrim = Schema.TaggedUnion({
    Positions: {
        start: Schema.Literals(['trim-start', 'space-start', 'space-first']).pipe(withDefault(Effect.succeed('trim-start'))),
        adjacent: Schema.Literals(['trim-adjacent', 'space-adjacent']).pipe(withDefault(Effect.succeed('trim-adjacent'))),
        end: Schema.Literals(['trim-end', 'space-end', 'allow-end']).pipe(withDefault(Effect.succeed('allow-end'))),
    },
    TrimAll: {},
    Auto: {},
});
const Autospacing = Schema.TaggedUnion({
    None: {},
    Spaced: {
        contexts: Schema.NonEmptyArray(Schema.Literals(['ideograph-alpha', 'ideograph-numeric', 'punctuation']))
            .check(Schema.isUnique())
            .pipe(withDefault(Effect.succeed(['ideograph-alpha', 'ideograph-numeric'] as const))),
        existing: Schema.Literals(['insert', 'replace']).pipe(withDefault(Effect.succeed('insert'))),
    },
    Auto: {},
});
const Autospace = Schema.Struct({ spacing: Autospacing.pipe(Schema.withConstructorDefault(Effect.succeed(Autospacing.cases.Spaced.make({})))), size: NonNegative.pipe(Schema.withConstructorDefault(Effect.succeed(0.125))) });

class CharacterStyle extends Schema.Class<CharacterStyle, { readonly brand: unique symbol }>('CharacterStyle')({
    size: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    weight: Weight.pipe(Schema.withConstructorDefault(Effect.succeed(400))),
    width: NonNegative.pipe(Schema.withConstructorDefault(Effect.succeed(100))),
    slope: Slope.pipe(Schema.withConstructorDefault(Effect.succeed(Slope.cases.Normal.make({})))),
    synthesis: Synthesis.pipe(Schema.withConstructorDefault(Effect.succeed(Synthesis.make({})))),
    smallCapScale: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(0.7))),
    sizeAdjust: Schema.OptionFromOptionalKey(SizeAdjust).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    emoji: Emoji.pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    caps: Caps,
    position: Position,
    ligatures: Ligatures.pipe(Schema.withConstructorDefault(Effect.succeed(Ligatures.make({})))),
    numeric: Numeric.pipe(Schema.withConstructorDefault(Effect.succeed(Numeric.make({})))),
    alternates: Alternates.pipe(Schema.withConstructorDefault(Effect.succeed(Alternates.make({})))),
    eastAsian: EastAsian.pipe(Schema.withConstructorDefault(Effect.succeed(EastAsian.make({})))),
    variations: Schema.Record(Tag, Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    opticalSizing: OpticalSizing.pipe(Schema.withConstructorDefault(Effect.succeed('auto'))),
    leading: Leading.pipe(Schema.withConstructorDefault(Effect.succeed(Leading.cases.Normal.make({})))),
    features: Schema.Record(Tag, Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    numberingSystem: Schema.OptionFromOptionalKey(Digits.System).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    marks: Marks.pipe(Schema.withConstructorDefault(Effect.succeed(Marks.make({})))),
    tracking: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    wordSpacing: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    language: Schema.OptionFromOptionalKey(Language).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    direction: Schema.OptionFromOptionalKey(TextDirection).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    kerning: Kerning.pipe(Schema.withConstructorDefault(Effect.succeed(Kerning.cases.Metrics.make({})))),
    transform: Transform.pipe(Schema.withConstructorDefault(Effect.succeed(Transform.make({})))),
    orientation: Orientation.pipe(Schema.withConstructorDefault(Effect.succeed('mixed'))),
    combine: Combine.pipe(Schema.withConstructorDefault(Effect.succeed(Combine.cases.None.make({})))),
    spacingTrim: SpacingTrim.pipe(Schema.withConstructorDefault(Effect.succeed(SpacingTrim.cases.Positions.make({ start: 'space-start' })))),
    autospace: Autospace.pipe(Schema.withConstructorDefault(Effect.succeed(Autospace.make({})))),
}) {
    static readonly Autospacing = Autospacing;
    static readonly Kerning = Kerning;
    static readonly Leading = Leading;
    static readonly Marks = Marks;
    static readonly Slope = Slope;
    static readonly SpacingTrim = SpacingTrim;
    static readonly Partial = Schema.Struct({
        size: Positive,
        weight: Weight,
        width: NonNegative,
        slope: Slope,
        synthesis: Synthesis.mapFields(Struct.map(Schema.optionalKey)),
        smallCapScale: Positive,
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
        direction: Schema.OptionFromNullOr(TextDirection),
        kerning: Kerning,
        transform: Transform.mapFields(Struct.map(Schema.optionalKey)),
        orientation: Orientation,
        combine: Combine,
        spacingTrim: SpacingTrim,
        autospace: Autospace.mapFields(Struct.map(Schema.optionalKey)),
    }).mapFields(Struct.map(Schema.optionalKey));
    static readonly separators: ReadonlySet<number> = new Set([0x20, 0xa0, 0x13_61, 0x1_01_00, 0x1_01_01, 0x1_03_9f, 0x1_09_1f]);
    static readonly of = (settings?: CharacterStyle | (typeof CharacterStyle.Partial)['Encoded']): CharacterStyle => {
        const given = settings === undefined || isStyle(settings) ? settings : CharacterStyle.make(UNSTYLED().#overlay(decodePartial(settings)));
        return given ?? UNSTYLED();
    };

    static readonly decode = (settings?: Parameters<typeof CharacterStyle.of>[0], base: CharacterStyle = CharacterStyle.of()): Effect.Effect<CharacterStyle, Schema.SchemaError> =>
        settings === undefined || isStyle(settings) ? Effect.succeed(settings ?? base) : Effect.flatMap(Schema.decodeEffect(CharacterStyle.Partial)(settings), (change) => base.merge(change));

    merge(change: (typeof CharacterStyle.Partial)['Type']) {
        return Effect.mapError(CharacterStyle.makeEffect(this.#overlay(change)), (issue) => new Schema.SchemaError(issue));
    }
    #overlay(change: (typeof CharacterStyle.Partial)['Type']) {
        return {
            ...this,
            ...Struct.evolve(change, {
                synthesis: (synthesis) => ({ ...this.synthesis, ...synthesis }),
                ligatures: (ligatures) => ({ ...this.ligatures, ...ligatures }),
                numeric: (numeric) => ({ ...this.numeric, ...numeric }),
                alternates: (alternates) => ({ ...this.alternates, ...alternates }),
                eastAsian: (eastAsian) => ({ ...this.eastAsian, ...eastAsian }),
                variations: (variations) => Record.filter({ ...this.variations, ...variations }, Predicate.isNotNull),
                marks: (marks) => ({ ...this.marks, ...marks }),
                features: (features) => Record.filter({ ...this.features, ...features }, Predicate.isNotNull),
                transform: (transform) => ({ ...this.transform, ...transform }),
                autospace: (autospace) => ({ ...this.autospace, ...autospace }),
            }),
        };
    }
    resolveFeatures(spaced = this.tracking !== 0): Features {
        return Record.fromEntries([
            ...(Kerning.guards.None(this.kerning) ? [['kern', 0] as const, ['vkrn', 0] as const] : []),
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
    lineHeight(face: { readonly ascender: number; readonly descender: number; readonly lineGap: number }, ink: { readonly ascent: number; readonly descent: number }) {
        return Leading.match(this.leading, { Normal: () => (face.ascender - face.descender + face.lineGap) * this.size, Auto: ({ ratio }) => ratio * this.size, Fixed: Struct.get('length'), Extents: ({ ratio }) => (ink.ascent + ink.descent) * ratio });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStyle = Schema.is(CharacterStyle);
const decodePartial = Schema.decodeSync(CharacterStyle.Partial);
const UNSTYLED = Function.constant(CharacterStyle.make({}));
const canonical = (tag: string) => Result.try(() => new Intl.Locale(tag).toString());
const choose = <T extends { readonly [K in keyof T]: { readonly [W in keyof T[K]]: Features } }>(tables: T, chosen: { readonly [K in keyof T]: keyof T[K] }) => Struct.keys(tables).flatMap(<K extends keyof T & string>(key: K) => Record.toEntries<string, number>(tables[key][chosen[key]]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterStyle };
