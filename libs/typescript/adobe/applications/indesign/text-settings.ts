import { Digits } from '@rasm/format/digits';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { TextDirection } from '@rasm/typography/text/direction';
import type { Capitalization, CharacterDirectionOptions, DigitsTypeOptions, Justification, KashidasOptions, Leading, OTFFigureStyle, PageSideOptions, ParagraphDirectionOptions, ParagraphJustificationOptions, Position, SingleWordJustification, TextDefault } from 'adobe:indesign';
import { Array, Effect, Equal, flow, Number, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NUMBERING = {
    DEFAULT_DIGITS: null,
    NATIVE_DIGITS: null,
    ARABIC_DIGITS: 'latn',
    HINDI_DIGITS: 'arab',
    FARSI_DIGITS: 'arabext',
    FULL_FARSI_DIGITS: 'arabext',
    THAI_DIGITS: 'thai',
    LAO_DIGITS: 'laoo',
    DEVANAGARI_DIGITS: 'deva',
    BENGALI_DIGITS: 'beng',
    GURMUKHI_DIGITS: 'guru',
    GUJARATI_DIGITS: 'gujr',
    ORIYA_DIGITS: 'orya',
    TAMIL_DIGITS: 'tamldec',
    TELUGU_DIGITS: 'telu',
    KANNADA_DIGITS: 'knda',
    MALAYALAM_DIGITS: 'mlym',
    TIBETAN_DIGITS: 'tibt',
    KHMER_DIGITS: 'khmr',
    BURMESE_DIGITS: 'mymr',
} as const satisfies Record<MemberName<typeof DigitsTypeOptions>, string | null>;
const ALIGNMENTS = {
    LEFT_ALIGN: { _tag: 'Aligned', edge: 'left' },
    CENTER_ALIGN: { _tag: 'Aligned', edge: 'center' },
    RIGHT_ALIGN: { _tag: 'Aligned', edge: 'right' },
    LEFT_JUSTIFIED: { _tag: 'Justified', edge: 'left' },
    CENTER_JUSTIFIED: { _tag: 'Justified', edge: 'center' },
    RIGHT_JUSTIFIED: { _tag: 'Justified', edge: 'right' },
    FULLY_JUSTIFIED: { _tag: 'Justified', edge: 'justified' },
    TO_BINDING_SIDE: { _tag: 'Aligned', edge: 'spine' },
    AWAY_FROM_BINDING_SIDE: { _tag: 'Aligned', edge: 'fore' },
} as const satisfies Record<MemberName<typeof Justification>, { readonly _tag: ParagraphStyle['alignment']['_tag']; readonly edge: string }>;
const SINGLE_WORDS = { LEFT_ALIGN: 'left', CENTER_ALIGN: 'center', RIGHT_ALIGN: 'right', FULLY_JUSTIFIED: 'justified' } as const satisfies Record<MemberName<typeof SingleWordJustification>, string>;
const SPINE_TO_FORE = { LEFT_HAND: 'RTL', RIGHT_HAND: 'LTR', SINGLE_SIDED: 'LTR' } as const satisfies Record<MemberName<typeof PageSideOptions>, TextDirection>;
const JUSTIFICATIONS = {
    NASKH_TATWEEL_JUSTIFICATION: { _tag: 'Tatweel', fractional: false },
    NASKH_TATWEEL_JUSTIFICATION_FRAC: { _tag: 'Tatweel', fractional: true },
    NASKH_KASHIDA_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
    NASKH_KASHIDA_JUSTIFICATION_FRAC: { _tag: 'Stretched', fractional: true },
    DEFAULT_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
    ARABIC_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
    NASKH_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
} as const satisfies Record<MemberName<typeof ParagraphJustificationOptions>, { readonly _tag: Exclude<ParagraphStyle['kashida']['_tag'], 'None'>; readonly fractional: boolean }>;
const kashidaWidths = { None: 0, Short: 1, Medium: 2, Long: 3 } as const;
const FEATURE_FLAGS = {
    otfTitling: 'titl',
    otfContextualAlternate: 'calt',
    otfDiscretionaryLigature: 'dlig',
    otfStylisticAlternate: 'salt',
    otfJustificationAlternate: 'jalt',
    ligatures: 'liga',
    otfLocale: 'locl',
    otfFraction: 'frac',
    otfOrdinal: 'ordn',
    otfSwash: 'swsh',
    otfHistorical: 'hist',
    otfSlashedZero: 'zero',
} as const satisfies { readonly [K in keyof TextDefault as TextDefault[K] extends boolean ? K : never]?: string };
const GLYPH_MEMBERS: Record.ReadonlyRecord<keyof Pick<TextDefault, 'capitalization' | 'otfFigureStyle' | 'position'>, Record.ReadonlyRecord<string, Meaning>> = {
    capitalization: { ALL_CAPS: { case: 'uppercase' }, LOWER_CASE: { case: 'lowercase' }, CAP_TO_SMALL_CAP: { tags: ['c2sc', 'smcp'] }, SMALL_CAPS: { tags: ['smcp'] }, NORMAL: {} } satisfies Record<MemberName<typeof Capitalization>, Meaning>,
    otfFigureStyle: { TABULAR_LINING: { tags: ['tnum', 'lnum'] }, PROPORTIONAL_OLDSTYLE: { tags: ['pnum', 'onum'] }, PROPORTIONAL_LINING: { tags: ['pnum', 'lnum'] }, TABULAR_OLDSTYLE: { tags: ['tnum', 'onum'] }, DEFAULT_VALUE: {} } satisfies Record<MemberName<typeof OTFFigureStyle>, Meaning>,
    position: { SUPERSCRIPT: { position: 'super' }, SUBSCRIPT: { position: 'sub' }, OT_SUPERSCRIPT: { tags: ['sups'] }, OT_SUBSCRIPT: { tags: ['subs'] }, OT_NUMERATOR: { tags: ['numr'] }, OT_DENOMINATOR: { tags: ['dnom'] }, NORMAL: {} } satisfies Record<MemberName<typeof Position>, Meaning>,
};
const SPACING = Record.map({ word: 'WordSpacing', letter: 'LetterSpacing', glyph: 'GlyphScaling' } as const, (suffix) => Record.map({ min: 'minimum', desired: 'desired', max: 'maximum' } as const, (prefix) => `${prefix}${suffix}` as const)) satisfies Record.ReadonlyRecord<
    string,
    Record.ReadonlyRecord<string, keyof TextDefault>
>;

const stylisticSets = Array.makeBy(20, (index) => `ss${String(index + 1).padStart(2, '0')}`);

// --- [TYPES] ---------------------------------------------------------------------------

type MemberName<E> = Extract<keyof E, Uppercase<string>>;
type Meaning = { readonly tags?: readonly string[]; readonly position?: CharacterStyle['position']; readonly case?: CharacterStyle['transform']['case'] };

const { thousandths, percent } = Record.map({ thousandths: 1000, percent: 100 }, (factor) => Schema.Finite.pipe(Schema.decode(SchemaTransformation.transform({ decode: (value: number) => value / factor, encode: (value: number) => value * factor }))));
const DirectionMember = Schema.Literals(['LEFT_TO_RIGHT_DIRECTION', 'RIGHT_TO_LEFT_DIRECTION'] as const satisfies readonly MemberName<typeof ParagraphDirectionOptions>[]).transform(['LTR', 'RTL']);
const Placement = Schema.Struct({ paragraphDirection: DirectionMember, side: Schema.optionalKey(Schema.Literals(Struct.keys(SPINE_TO_FORE))) });
const alignmentMembers = Schema.Struct({ justification: Schema.Literals(Struct.keys(ALIGNMENTS)), singleWordJustification: Schema.optionalKey(Schema.Literals(Struct.keys(SINGLE_WORDS))) });
const numberingSystem = Schema.Struct({ digitsType: Schema.Literals(Struct.keys(NUMBERING)) }).pipe(
    Schema.decodeTo(Schema.toType(CharacterStyle.fields.numberingSystem), {
        decode: SchemaGetter.transform(({ digitsType }) => Option.flatMap(Option.fromNullOr(NUMBERING[digitsType]), Digits.of)),
        encode: SchemaGetter.transformEffect(flow(Option.map(Struct.get('system')), Option.getOrNull, (digits) => Effect.all({ digitsType: inverse(NUMBERING, Equal.equals(digits), `No digitsType member for ${digits}`) }))),
    }),
);
const kashida = Schema.Struct({ kashidas: Schema.Literals(['DEFAULT_KASHIDAS', 'KASHIDAS_OFF'] satisfies MemberName<typeof KashidasOptions>[]), paragraphJustification: Schema.optionalKey(Schema.Literals(Struct.keys(JUSTIFICATIONS))), paragraphKashidaWidth: Schema.Literals(Record.values(kashidaWidths)) }).pipe(
    Schema.decodeTo(Schema.toType(ParagraphStyle.fields.kashida), {
        decode: SchemaGetter.transform(({ kashidas, paragraphJustification = 'DEFAULT_JUSTIFICATION', paragraphKashidaWidth }) =>
            kashidas === 'KASHIDAS_OFF' || paragraphKashidaWidth === kashidaWidths.None
                ? ParagraphStyle.Kashida.cases.None.make({})
                : ParagraphStyle.Kashida.cases[JUSTIFICATIONS[paragraphJustification]._tag].make({ fractional: JUSTIFICATIONS[paragraphJustification].fractional, lower: paragraphKashidaWidth, upper: paragraphKashidaWidth }),
        ),
        encode: SchemaGetter.transformEffect(
            ParagraphStyle.Kashida.matchOrElse({ None: () => Effect.succeed({ kashidas: 'KASHIDAS_OFF' as const, paragraphKashidaWidth: kashidaWidths.None }) }, ({ _tag, fractional, lower, upper }) =>
                Effect.all({
                    kashidas: Effect.succeed('DEFAULT_KASHIDAS' as const),
                    paragraphJustification: inverse(JUSTIFICATIONS, Equal.equals({ _tag, fractional }), `No paragraphJustification for ${_tag}`),
                    paragraphKashidaWidth: Effect.fromOption(Array.findFirst(Record.values(kashidaWidths), Predicate.and(Equal.equals(lower), Equal.equals(upper))), () => new SchemaIssue.InvalidValue({ message: `No paragraphKashidaWidth for [${lower}, ${upper}]` })),
                }),
            ),
        ),
    }),
);
const marks = Schema.Struct(Struct.Record(['x', 'y'], thousandths)).pipe(Schema.encodeKeys({ x: 'xOffsetDiacritic', y: 'yOffsetDiacritic' } as const satisfies Record<'x' | 'y', keyof TextDefault>));
const Glyphs = Schema.Struct(Struct.pick(CharacterStyle.fields, ['features', 'position', 'transform']));
const glyphs = Schema.Struct({ otfStylisticSets: Schema.Int, ...Record.map(FEATURE_FLAGS, () => Schema.Boolean), ...Record.map(GLYPH_MEMBERS, (table) => Schema.Literals(Record.keys(table))), opentypeFeatures: Schema.Tuple([Schema.String, Schema.Finite]).pipe(Schema.Array, Schema.optionalKey) }).pipe(
    Schema.decodeTo(Schema.toType(Glyphs), {
        decode: SchemaGetter.transform(({ otfStylisticSets, opentypeFeatures = [], ...held }) => {
            const { tags, position, transform } = meaning(held);
            return {
                features: { ...Record.fromIterableWith([...stylisticSets.filter((_, bit) => Math.floor(otfStylisticSets / 2 ** bit) % 2 === 1), ...tags], (tag) => [tag, 1]), ...Record.mapEntries(FEATURE_FLAGS, (tag, flag) => [tag, Number.Number(held[flag])]), ...Record.fromEntries(opentypeFeatures) },
                position,
                transform,
            };
        }),
        encode: SchemaGetter.transformEffect(({ features, position, transform }) => {
            const isFlagged = (tag: string) => Option.exists(Record.get(features, tag), Number.isGreaterThan(0));
            const isWanted = ({ tags = [], position: placed = position, case: letters = transform.case }: Meaning) => tags.every(isFlagged) && placed === position && letters === transform.case;
            return Effect.all(Record.map(GLYPH_MEMBERS, (table, name) => inverse(table, isWanted, `No ${name} member for the chosen features`))).pipe(
                Effect.filterOrFail(
                    (members) => Equal.equals(Struct.pick(meaning(members), ['position', 'transform']), { position, transform }),
                    () => new SchemaIssue.InvalidValue({ message: `No capitalization member for the ${transform.case} transform` }),
                ),
                Effect.map((members) => {
                    const owned = new Set<string>([...stylisticSets, ...Record.values(FEATURE_FLAGS), ...meaning(members).tags]);
                    return {
                        otfStylisticSets: Number.sumAll(stylisticSets.map((tag, bit) => Number.Number(isFlagged(tag)) * 2 ** bit)),
                        ...Record.map(FEATURE_FLAGS, isFlagged),
                        ...members,
                        ...Record.getSomes({ opentypeFeatures: Option.liftPredicate(Record.toEntries(Record.filter(features, (_, tag) => !owned.has(tag))), Array.isReadonlyArrayNonEmpty) }),
                    };
                }),
            );
        }),
    }),
);
const spacing = Schema.Struct(Struct.Record(Array.flatMap(Record.values(SPACING), Record.values), percent)).pipe(
    Schema.decodeTo(Schema.toType(ParagraphStyle.fields.spacing), {
        decode: SchemaGetter.transform((members) => Record.map(SPACING, (bounds) => Record.map(bounds, (member) => members[member]))),
        encode: SchemaGetter.transform((values) => Record.collect(SPACING, (axis, bounds) => Struct.renameKeys(values[axis], bounds)).reduce((all, each) => Struct.assign(all, each))),
    }),
);
const hostSettings = {
    paragraph: Schema.Struct({
        direction: Schema.Struct({ paragraphDirection: Schema.optionalKey(DirectionMember) }).pipe(
            Schema.decodeTo(Schema.toType(ParagraphStyle.fields.direction), {
                decode: SchemaGetter.transform(flow(Struct.get('paragraphDirection'), Option.fromUndefinedOr)),
                encode: SchemaGetter.transformEffect((direction) => Effect.all({ paragraphDirection: Effect.fromOption(direction, () => new SchemaIssue.InvalidValue({ message: 'No paragraphDirection member for the first strong character' })) })),
            }),
        ),
        kashida,
        spacing,
        space: ParagraphStyle.Space.pipe(Schema.encodeKeys({ before: 'spaceBefore', after: 'spaceAfter' } as const satisfies Record<'before' | 'after', keyof TextDefault>)),
    }),
    character: Schema.Struct({
        size: Schema.Struct({ pointSize: Schema.toType(CharacterStyle.fields.size) }).pipe(Schema.decodeTo(Schema.toType(CharacterStyle.fields.size), { decode: SchemaGetter.transform(Struct.get('pointSize')), encode: SchemaGetter.transform((pointSize) => ({ pointSize })) })),
        direction: Schema.Struct({ characterDirection: Schema.Union([DirectionMember, Schema.Literal('DEFAULT_DIRECTION' satisfies MemberName<typeof CharacterDirectionOptions>)]) }).pipe(
            Schema.decodeTo(Schema.toType(CharacterStyle.fields.direction), {
                decode: SchemaGetter.transform(flow(Struct.get('characterDirection'), Option.liftPredicate(Schema.is(TextDirection)))),
                encode: SchemaGetter.transform((direction) => ({ characterDirection: Option.getOrElse(direction, () => 'DEFAULT_DIRECTION' as const) })),
            }),
        ),
        numberingSystem,
        glyphs,
        marks,
        leading: Schema.Union([Schema.Struct({ leading: Schema.Literal('AUTO' satisfies MemberName<typeof Leading>), autoLeading: percent }), Schema.Struct({ leading: Schema.Finite })]).pipe(
            Schema.decodeTo(Schema.toType(CharacterStyle.fields.leading), {
                decode: SchemaGetter.transform((line) => (line.leading === 'AUTO' ? { _tag: 'Auto' as const, ratio: line.autoLeading } : { _tag: 'Fixed' as const, length: line.leading })),
                encode: SchemaGetter.transformEffect(
                    CharacterStyle.Leading.match({
                        Auto: ({ ratio }) => Effect.succeed({ leading: 'AUTO' as const, autoLeading: ratio }),
                        Fixed: ({ length }) => Effect.succeed({ leading: length }),
                        Normal: () => Effect.fail(new SchemaIssue.InvalidValue({ message: 'No leading member for Normal' })),
                        Extents: ({ ratio }) => Effect.fail(new SchemaIssue.InvalidValue({ message: `No leading member for Extents ${ratio}` })),
                    }),
                ),
            }),
        ),
    }),
    preferences: Schema.Struct({
        smallCapScale: Schema.Struct({ smallCap: percent }).pipe(
            Schema.decodeTo(Schema.toType(CharacterStyle.fields.smallCapScale), {
                decode: SchemaGetter.transform(Struct.get('smallCap')),
                encode: SchemaGetter.transformEffect((scale) => Effect.fail(new SchemaIssue.InvalidValue({ message: `No smallCap member for ${scale} per text: Small Cap is a document preference InDesign cannot set per text` }))),
            }),
        ),
    }),
};
class TextSettings extends Schema.Class<TextSettings, { readonly brand: unique symbol }>('TextSettings')({
    paragraph: Schema.Struct(Struct.pick(ParagraphStyle.fields, ['direction', 'alignment', 'spacing', 'kashida', 'space'])),
    character: Schema.Struct({
        size: CharacterStyle.fields.size.annotate({ description: 'Output units per em. Use 1 for em units' }),
        smallCapScale: CharacterStyle.fields.smallCapScale.annotate({ description: 'Size of synthesized small capitals relative to the character size, from InDesign Small Cap. Chrome uses 0.7' }),
        ...Glyphs.fields,
        ...Struct.pick(CharacterStyle.fields, ['direction', 'numberingSystem', 'marks', 'leading']),
    }),
}) {
    static readonly kashidaWidths = kashidaWidths;
    static readonly stylisticSets = stylisticSets;
    static readonly encodeDeltas = Schema.encodeEffect(Schema.Struct({ kerning: thousandths, tracking: thousandths, baselineShift: Schema.Finite, marks }));
    static readonly decodeIncrement = Schema.decodeEffect(thousandths);
    static readonly Placement = Placement;
    static readonly Glyphs = Glyphs;
    static readonly codec = (placement: typeof Placement.Type) => sections(placement);

    toJSON() {
        return Option.getOrUndefined(encodeSettings(this));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeSettings = Schema.encodeOption(Schema.toCodecJson(TextSettings));
const meaning = (members: Record.ReadonlyRecord<keyof typeof GLYPH_MEMBERS, string>) => {
    const held = Record.map(GLYPH_MEMBERS, (table, name) => table[members[name]] ?? {});
    return { tags: Record.values(held).flatMap(({ tags = [] }) => tags), position: held.position.position ?? 'normal', transform: { case: held.capitalization.case ?? 'none', fullWidth: false, fullSizeKana: false } };
};
const inverse = <K extends string, V>(table: Record.ReadonlyRecord<K, V>, wanted: Predicate.Predicate<V>, message: string) =>
    Effect.fromOption(
        Option.map(Record.findFirst(table, wanted), ([member]) => member),
        () => new SchemaIssue.InvalidValue({ message }),
    );
const sections = ({ paragraphDirection, side = 'SINGLE_SIDED' }: typeof Placement.Type) => {
    const [left, right] = TextDirection.toVisual(paragraphDirection, 'start' as const, 'end' as const);
    const [spine, fore] = TextDirection.toVisual(SPINE_TO_FORE[side], left, right);
    const sided = { left, center: 'center', right, justified: 'justified', spine, fore } as const;
    const justifications = Record.map(ALIGNMENTS, ({ _tag, edge }) => ({ _tag, side: sided[edge] }));
    const meanings: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>> = { digitsType: NUMBERING, paragraphJustification: JUSTIFICATIONS, justification: justifications, ...GLYPH_MEMBERS };
    const alignment = alignmentMembers.pipe(
        Schema.decodeTo(Schema.toType(ParagraphStyle.fields.alignment), {
            decode: SchemaGetter.transform(({ justification, singleWordJustification = 'FULLY_JUSTIFIED' }) => {
                const { _tag, edge } = ALIGNMENTS[justification];
                return _tag === 'Aligned' ? { _tag, side: sided[edge] } : { _tag, last: sided[edge], single: sided[SINGLE_WORDS[singleWordJustification]] };
            }),
            encode: SchemaGetter.transformEffect(
                ParagraphStyle.Alignment.match({
                    Aligned: (aligned) => Effect.all({ justification: inverse(justifications, Equal.equals(aligned), `No justification member for ${aligned._tag} ${aligned.side}`) }),
                    Justified: ({ _tag, last, single }) =>
                        Effect.all({ justification: inverse(justifications, Equal.equals({ _tag, side: last }), `No justification member for ${_tag} ${last}`), singleWordJustification: inverse(SINGLE_WORDS, (word) => sided[word] === single, `No singleWordJustification member for ${single}`) }),
                }),
            ),
        }),
    );
    return { meanings, schema: Schema.Struct({ ...hostSettings, paragraph: hostSettings.paragraph.mapFields(Struct.assign({ alignment })) }) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextSettings };
