import { Digits } from '@rasm/intl/digits';
import { type Array, Effect, Function, Option, Predicate, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { Tag } from '#/font/tag';
import { VARIANTS } from '#/style/variants';
import { withoutDefaults } from '#/style/without-defaults';
import { TextDirection } from '#/text/direction';

// --- [VALUES] --------------------------------------------------------------------------

const OBLIQUE = 14;
const SLANTS = { clockwise: 1, counterclockwise: -1 } as const;

const ALTERNATES = { keywords: { historical: { normal: {}, 'historical-forms': { hist: 1 } } }, indexed: { stylistic: ['salt'], swash: ['swsh', 'cswh'], ornaments: ['ornm'], annotation: ['nalt'] } } as const;

const LIGATURES = {
    common: { normal: {}, 'common-ligatures': { liga: 1, clig: 1 }, 'no-common-ligatures': { liga: 0, clig: 0 } },
    discretionary: { normal: {}, 'discretionary-ligatures': { dlig: 1 }, 'no-discretionary-ligatures': { dlig: 0 } },
    historical: { normal: {}, 'historical-ligatures': { hlig: 1 }, 'no-historical-ligatures': { hlig: 0 } },
    contextual: { normal: {}, contextual: { calt: 1 }, 'no-contextual': { calt: 0 } },
} as const;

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

const withDefault =
    <S extends Schema.Top & Schema.WithoutConstructorDefault>(value: NoInfer<S['Type']>) =>
    (schema: S) => {
        const fallback = Effect.succeed(value);
        return schema.pipe(Schema.withDecodingDefaultTypeKey<S>(fallback), Schema.withConstructorDefault<Schema.withDecodingDefaultTypeKey<S>>(fallback));
    };

const keywords = Struct.lambda<Keywords>((table) => Schema.Literals(Struct.keys(table)).pipe(Schema.withConstructorDefault(Effect.succeed('normal' as const))));

const Allowance = Schema.Literals(['auto', 'none']);
const Index = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 99 }));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Slope = Schema.TaggedUnion({ Normal: {}, Italic: { slant: Schema.OptionFromOptionalKey(Schema.Literals(Struct.keys(SLANTS))).pipe(Schema.withConstructorDefault(Effect.succeedNone)) }, Oblique: { angle: Schema.Finite.check(Schema.isBetween({ minimum: -90, maximum: 90 })).pipe(withDefault(OBLIQUE)) } });
const Synthesis = Schema.Struct({ ...Struct.Record(['weight', 'smallCaps', 'position'], Allowance.pipe(Schema.withConstructorDefault(Effect.succeed('auto')))), style: Schema.Literals([...Allowance.literals, 'oblique-only']).pipe(Schema.withConstructorDefault(Effect.succeed('auto'))) });
const SizeAdjust = Schema.Struct({ metric: Schema.Literals(['ex-height', 'cap-height', 'ch-width', 'ic-width', 'ic-height']).pipe(withDefault('ex-height')), value: Schema.TaggedUnion({ FromFont: {}, Number: { ratio: NonNegative } }) });
const Ligatures = Schema.Struct(Struct.map(LIGATURES, keywords));
const Numeric = Schema.Struct(Struct.map(VARIANTS.numeric, keywords));
const EastAsian = Schema.Struct(Struct.map(VARIANTS.eastAsian, keywords));

const Alternates = Schema.Struct({
    ...Struct.map(ALTERNATES.keywords, keywords),
    ...Struct.Record(Struct.keys(ALTERNATES.indexed), Schema.OptionFromOptionalKey(Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    styleset: Schema.Array(Index).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    characterVariant: Schema.Array(Schema.Struct({ variant: Index, value: Schema.Natural.pipe(withDefault(1)) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
});

const Leading = Schema.TaggedUnion({
    Normal: {},
    Auto: { ratio: Positive.annotate({ description: 'Line height over the size, as in CSS line-height <number>' }) },
    Fixed: { length: Positive.annotate({ description: 'Line height in output units, as in CSS line-height <length>' }) },
    Extents: { ratio: Positive.pipe(withDefault(1), Schema.annotateEncoded({ description: 'Ratio over the prior line descent plus the current line ascent, including marks' })) },
}).annotate({ description: 'Normal uses the face ascender, descender, and line gap' });

const Marks = Schema.Struct({ x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))), y: Schema.Finite.annotate({ description: 'Em away from the base, downward for marks below it' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))) });

const Language = Schema.String.pipe(
    Schema.decodeTo(
        Schema.String.check(Schema.makeFilter((tag: string) => Result.match(canonical(tag), { onFailure: () => false, onSuccess: (form) => form === tag }), { expected: 'canonical BCP 47 language tag' })),
        SchemaTransformation.transform({ decode: (tag) => Result.getOrElse(canonical(tag), () => tag), encode: Function.identity }),
    ),
);

const Fit = {
    boundary: Schema.Struct({ slant: Schema.Finite.pipe(withDefault(0)), ...Struct.Record(['top', 'bottom'], Schema.OptionFromOptionalKey(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeedNone))) })
        .check(Schema.makeFilter(({ top, bottom }) => !Option.exists(Option.all([top, bottom]), ([upper, lower]) => lower >= upper), { expected: 'bottom < top' }))
        .pipe(withDefault({ slant: 0, top: Option.none(), bottom: Option.none() })),
    gap: Schema.OptionFromOptionalKey(Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
};

const Joins = Schema.Struct({ rows: Schema.Array(Schema.Struct({ side: Schema.Literals(['following', 'preceding']), groups: Schema.Array(Schema.String), ...Fit })).pipe(withDefault([])), fallback: Schema.Struct(Fit).pipe(withDefault(Schema.Struct(Fit).make({}))), rise: NonNegative.pipe(withDefault(0)) }).annotate({
    description: 'Gaps between cursive joins in em. A row applies to joins facing a letter of its ICU joining groups',
});

const Kerning = Schema.TaggedUnion({ Metrics: {}, Optical: { joins: Joins.pipe(withDefault(Joins.make({}))), prior: Schema.OptionFromOptionalKey(Schema.Struct({ depth: Unit, scale: Unit, residual: NonNegative })).pipe(Schema.withConstructorDefault(Effect.succeedNone)) }, None: {} });

const Transform = Schema.Struct({ case: Schema.Literals(['none', 'uppercase', 'lowercase', 'capitalize', 'math-auto']).pipe(Schema.withConstructorDefault(Effect.succeed('none'))), ...Struct.Record(['fullWidth', 'fullSizeKana'], Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false)))) }).check(
    Schema.makeFilter(({ case: form, fullWidth, fullSizeKana }) => form !== 'math-auto' || (!fullWidth && !fullSizeKana), { expected: 'math-auto apart from full-width and full-size-kana' }),
);

const Combine = Schema.TaggedUnion({ None: {}, All: {}, Digits: { count: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 4 })).pipe(withDefault(2)) } });

const SpacingTrim = Schema.TaggedUnion({
    Positions: { start: Schema.Literals(['trim-start', 'space-start', 'space-first']).pipe(withDefault('trim-start')), adjacent: Schema.Literals(['trim-adjacent', 'space-adjacent']).pipe(withDefault('trim-adjacent')), end: Schema.Literals(['trim-end', 'space-end', 'allow-end']).pipe(withDefault('allow-end')) },
    TrimAll: {},
    Auto: {},
});

const Autospacing = Schema.TaggedUnion({
    None: {},
    Spaced: {
        contexts: Schema.NonEmptyArray(Schema.Literals(['ideograph-alpha', 'ideograph-numeric', 'punctuation']))
            .check(Schema.isUnique())
            .pipe(withDefault(['ideograph-alpha', 'ideograph-numeric'] as const)),
        existing: Schema.Literals(['insert', 'replace']).pipe(withDefault('insert')),
    },
    Auto: {},
});

const Autospace = Schema.Struct({ spacing: Autospacing.pipe(Schema.withConstructorDefault(Effect.succeed(Autospacing.cases.Spaced.make({})))), size: NonNegative.pipe(Schema.withConstructorDefault(Effect.succeed(0.125))) });

class CharacterStyle extends Schema.Class<CharacterStyle, { readonly brand: unique symbol }>('CharacterStyle')({
    size: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    weight: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1000 })).pipe(Schema.withConstructorDefault(Effect.succeed(400))),
    width: NonNegative.pipe(Schema.withConstructorDefault(Effect.succeed(100))),
    slope: Slope.pipe(Schema.withConstructorDefault(Effect.succeed(Slope.cases.Normal.make({})))),
    synthesis: Synthesis.pipe(Schema.withConstructorDefault(Effect.succeed(Synthesis.make({})))),
    smallCapScale: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(0.7))),
    sizeAdjust: Schema.OptionFromOptionalKey(SizeAdjust).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    emoji: Schema.Literals(['normal', 'text', 'emoji', 'unicode']).pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    caps: keywords(VARIANTS.keywords.caps),
    position: keywords(VARIANTS.keywords.position),
    ligatures: Ligatures.pipe(Schema.withConstructorDefault(Effect.succeed(Ligatures.make({})))),
    numeric: Numeric.pipe(Schema.withConstructorDefault(Effect.succeed(Numeric.make({})))),
    alternates: Alternates.pipe(Schema.withConstructorDefault(Effect.succeed(Alternates.make({})))),
    eastAsian: EastAsian.pipe(Schema.withConstructorDefault(Effect.succeed(EastAsian.make({})))),
    variations: Schema.Record(Tag, Schema.Finite).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    opticalSizing: Allowance.pipe(Schema.withConstructorDefault(Effect.succeed('auto'))),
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
    orientation: Schema.Literals(['mixed', 'upright', 'sideways']).pipe(Schema.withConstructorDefault(Effect.succeed('mixed'))),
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
        ...withoutDefaults(CharacterStyle.fields),
        synthesis: Synthesis.mapFields(Struct.map(Schema.optionalKey)),
        sizeAdjust: Schema.OptionFromNullOr(SizeAdjust),
        ligatures: Ligatures.mapFields(Struct.map(Schema.optionalKey)),
        numeric: Numeric.mapFields(Struct.map(Schema.optionalKey)),
        alternates: Alternates.mapFields((fields) => Struct.map({ ...fields, ...Struct.Record(Struct.keys(ALTERNATES.indexed), Schema.OptionFromNullOr(Schema.Natural)) }, Schema.optionalKey)),
        eastAsian: EastAsian.mapFields(Struct.map(Schema.optionalKey)),
        variations: Schema.Record(Tag, Schema.NullOr(Schema.Finite)),
        features: Schema.Record(Tag, Schema.NullOr(Schema.Natural)),
        numberingSystem: Schema.OptionFromNullOr(Digits.System),
        marks: Marks.mapFields(Struct.map(Schema.optionalKey)),
        language: Schema.OptionFromNullOr(Language),
        direction: Schema.OptionFromNullOr(TextDirection),
        transform: Transform.mapFields(Struct.map(Schema.optionalKey)),
        autospace: Autospace.mapFields(Struct.map(Schema.optionalKey)),
    }).mapFields(Struct.map(Schema.optionalKey));

    static readonly separators: ReadonlySet<number> = new Set([0x20, 0xa0, 0x13_61, 0x1_01_00, 0x1_01_01, 0x1_03_9f, 0x1_09_1f]);

    static readonly of = (settings?: CharacterStyle | (typeof CharacterStyle.Partial)['Encoded']): CharacterStyle => (settings === undefined || isStyle(settings) ? (settings ?? UNSTYLED) : CharacterStyle.make(UNSTYLED.#overlay(decodePartial(settings))));

    static readonly decode = (settings?: Parameters<typeof CharacterStyle.of>[0], base: CharacterStyle = UNSTYLED): Effect.Effect<CharacterStyle, Schema.SchemaError> =>
        settings === undefined || isStyle(settings) ? Effect.succeed(settings ?? base) : Effect.flatMap(Schema.decodeEffect(CharacterStyle.Partial)(settings), (change) => base.merge(change));

    static readonly withDefault = withDefault;

    merge(change: (typeof CharacterStyle.Partial)['Type']) {
        return Effect.mapError(CharacterStyle.makeEffect(this.#overlay(change)), (issue) => new Schema.SchemaError(issue));
    }

    resolveFeatures(isLetterSpaced = this.tracking !== 0): Features {
        return Record.fromEntries([
            ...(Kerning.guards.None(this.kerning) ? [['kern', 0] as const, ['vkrn', 0] as const] : []),
            ...choose(VARIANTS.keywords, this),
            ...choose(LIGATURES, this.ligatures),
            ...choose(VARIANTS.numeric, this.numeric),
            ...choose(VARIANTS.eastAsian, this.eastAsian),
            ...choose(ALTERNATES.keywords, this.alternates),
            ...Record.toEntries(ALTERNATES.indexed).flatMap(([field, tags]) => Option.toArray(this.alternates[field]).flatMap((index) => tags.map((tag) => [tag, index] as const))),
            ...this.alternates.styleset.map((set) => [`ss${String(set).padStart(2, '0')}`, 1] as const),
            ...this.alternates.characterVariant.map(({ variant, value }) => [`cv${String(variant).padStart(2, '0')}`, value] as const),
            ...(isLetterSpaced ? Record.toEntries(OPTIONAL) : []),
            ...Record.toEntries(this.features),
        ]);
    }

    angle() {
        return Slope.match(this.slope, { Normal: () => 0, Italic: ({ slant }) => Option.match(slant, { onNone: () => 1, onSome: (side) => SLANTS[side] }) * OBLIQUE, Oblique: Struct.get('angle') });
    }

    lineHeight(face: { readonly ascender: number; readonly descender: number; readonly lineGap: number }, ink: { readonly ascent: number; readonly descent: number }) {
        return Leading.match(this.leading, { Normal: () => (face.ascender - face.descender + face.lineGap) * this.size, Auto: ({ ratio }) => ratio * this.size, Fixed: Struct.get('length'), Extents: ({ ratio }) => (ink.ascent + ink.descent) * ratio });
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePartial = Schema.decodeSync(CharacterStyle.Partial);
const isStyle = Schema.is(CharacterStyle);
const UNSTYLED = CharacterStyle.make({});

const canonical = (tag: string) => Result.try(() => new Intl.Locale(tag).toString());
const choose = <T extends { readonly [K in keyof T]: { readonly [W in keyof T[K]]: Features } }>(tables: T, selection: { readonly [K in keyof T]: keyof T[K] }) => Struct.keys(tables).flatMap(<K extends keyof T & string>(key: K) => Record.toEntries<string, number>(tables[key][selection[key]]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterStyle };
