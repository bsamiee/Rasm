import { Digits } from '@rasm/intl/digits';
import { CharacterStyle } from '@rasm/typesetting/style/character';
import { ParagraphStyle } from '@rasm/typesetting/style/paragraph';
import { TextDirection } from '@rasm/typesetting/text/direction';
import type { Capitalization, CharacterDirectionOptions, DigitsTypeOptions, Justification, KashidasOptions, Leading, OTFFigureStyle, PageSideOptions, ParagraphDirectionOptions, ParagraphJustificationOptions, Position, SingleWordJustification, TextDefault } from 'adobe:indesign';
import { Array, Effect, Equal, flow, Number, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

// --- [PARAGRAPH]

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

const SINGLE_WORD_ALIGNMENTS = { LEFT_ALIGN: 'left', CENTER_ALIGN: 'center', RIGHT_ALIGN: 'right', FULLY_JUSTIFIED: 'justified' } as const satisfies Record<MemberName<typeof SingleWordJustification>, string>;
const SPINE_TO_FORE = { LEFT_HAND: 'RTL', RIGHT_HAND: 'LTR', SINGLE_SIDED: 'LTR' } as const satisfies Record<MemberName<typeof PageSideOptions>, TextDirection>;

const KASHIDA_JUSTIFICATIONS = {
    NASKH_TATWEEL_JUSTIFICATION: { _tag: 'Tatweel', fractional: false },
    NASKH_TATWEEL_JUSTIFICATION_FRAC: { _tag: 'Tatweel', fractional: true },
    NASKH_KASHIDA_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
    NASKH_KASHIDA_JUSTIFICATION_FRAC: { _tag: 'Stretched', fractional: true },
    DEFAULT_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
    ARABIC_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
    NASKH_JUSTIFICATION: { _tag: 'Stretched', fractional: false },
} as const satisfies Record<MemberName<typeof ParagraphJustificationOptions>, { readonly _tag: Exclude<ParagraphStyle['kashida']['_tag'], 'None'>; readonly fractional: boolean }>;

const kashidaWidths = { None: 0, Short: 1, Medium: 2, Long: 3 } as const;

const SPACING = Record.map({ word: 'WordSpacing', letter: 'LetterSpacing', glyph: 'GlyphScaling' } as const, (suffix) => Record.map({ min: 'minimum', desired: 'desired', max: 'maximum' } as const, (prefix) => `${prefix}${suffix}` as const)) satisfies Record.ReadonlyRecord<
    string,
    Record.ReadonlyRecord<string, keyof TextDefault>
>;

// --- [CHARACTER]

const NUMBERING_SYSTEMS = {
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

const CAPITALIZATIONS = {
    CAP_TO_SMALL_CAP: { caps: 'all-small-caps', case: 'none', tags: ['c2sc', 'smcp'] },
    SMALL_CAPS: { caps: 'small-caps', case: 'none', tags: ['smcp'] },
    ALL_CAPS: { caps: 'normal', case: 'uppercase', tags: [] },
    LOWER_CASE: { caps: 'normal', case: 'lowercase', tags: [] },
    NORMAL: { caps: 'normal', case: 'none', tags: [] },
} as const satisfies Record<MemberName<typeof Capitalization>, Pick<CharacterStyle, 'caps'> & Pick<CharacterStyle['transform'], 'case'> & Tagged>;

const CAPS = Record.values(CAPITALIZATIONS).filter(({ tags }) => tags.length > 0);

const POSITIONS = {
    OT_SUPERSCRIPT: { position: 'normal', tags: ['sups'] },
    OT_SUBSCRIPT: { position: 'normal', tags: ['subs'] },
    OT_NUMERATOR: { position: 'normal', tags: ['numr'] },
    OT_DENOMINATOR: { position: 'normal', tags: ['dnom'] },
    SUPERSCRIPT: { position: 'super', tags: [] },
    SUBSCRIPT: { position: 'sub', tags: [] },
    NORMAL: { position: 'normal', tags: [] },
} as const satisfies Record<MemberName<typeof Position>, Pick<CharacterStyle, 'position'> & Tagged>;

const FIGURE_STYLES = { TABULAR_LINING: ['tnum', 'lnum'], PROPORTIONAL_OLDSTYLE: ['pnum', 'onum'], PROPORTIONAL_LINING: ['pnum', 'lnum'], TABULAR_OLDSTYLE: ['tnum', 'onum'], DEFAULT_VALUE: [] } as const satisfies Record<MemberName<typeof OTFFigureStyle>, readonly string[]>;

const stylisticSets = Array.makeBy(20, (index) => `ss${String(index + 1).padStart(2, '0')}`);

// --- [TYPES] ---------------------------------------------------------------------------

type MemberName<E> = Extract<keyof E, Uppercase<string>>;

interface Tagged {
    readonly tags: readonly string[];
}

const Glyphs = Schema.Struct(Struct.pick(CharacterStyle.fields, ['caps', 'position', 'transform', 'features']));
type Glyphs = typeof Glyphs.Type;

const { thousandths, percent } = Record.map({ thousandths: 1000, percent: 100 }, (factor) => Schema.Finite.pipe(Schema.decode(SchemaTransformation.transform({ decode: (value: number) => value / factor, encode: (value: number) => value * factor }))));
const DirectionMember = Schema.Literals(['LEFT_TO_RIGHT_DIRECTION', 'RIGHT_TO_LEFT_DIRECTION'] as const satisfies readonly MemberName<typeof ParagraphDirectionOptions>[]).transform(['LTR', 'RTL']);

const AlignmentContext = Schema.Struct({ paragraphDirection: DirectionMember, side: Schema.optionalKey(Schema.Literals(Struct.keys(SPINE_TO_FORE))) });
const alignmentMembers = Schema.Struct({ justification: Schema.Literals(Struct.keys(ALIGNMENTS)), singleWordJustification: Schema.optionalKey(Schema.Literals(Struct.keys(SINGLE_WORD_ALIGNMENTS))) });

const kashida = Schema.Struct({ kashidas: Schema.Literals(['DEFAULT_KASHIDAS', 'KASHIDAS_OFF'] satisfies MemberName<typeof KashidasOptions>[]), paragraphJustification: Schema.optionalKey(Schema.Literals(Struct.keys(KASHIDA_JUSTIFICATIONS))), paragraphKashidaWidth: Schema.Literals(Record.values(kashidaWidths)) }).pipe(
    Schema.decodeTo(Schema.toType(ParagraphStyle.fields.kashida), {
        decode: SchemaGetter.transform(({ kashidas, paragraphJustification = 'DEFAULT_JUSTIFICATION', paragraphKashidaWidth }) =>
            kashidas === 'KASHIDAS_OFF' || paragraphKashidaWidth === kashidaWidths.None
                ? ParagraphStyle.Kashida.cases.None.make({})
                : ParagraphStyle.Kashida.cases[KASHIDA_JUSTIFICATIONS[paragraphJustification]._tag].make({ fractional: KASHIDA_JUSTIFICATIONS[paragraphJustification].fractional, lower: paragraphKashidaWidth, upper: paragraphKashidaWidth }),
        ),
        encode: SchemaGetter.transformEffect(
            ParagraphStyle.Kashida.matchOrElse({ None: () => Effect.succeed({ kashidas: 'KASHIDAS_OFF' as const, paragraphKashidaWidth: kashidaWidths.None }) }, ({ _tag, fractional, lower, upper }) =>
                Effect.all({
                    kashidas: Effect.succeed('DEFAULT_KASHIDAS' as const),
                    paragraphJustification: findMember(KASHIDA_JUSTIFICATIONS, Equal.equals({ _tag, fractional }), `No paragraphJustification for ${_tag}`),
                    paragraphKashidaWidth: Effect.fromOption(Array.findFirst(Record.values(kashidaWidths), Predicate.and(Equal.equals(lower), Equal.equals(upper))), () => new SchemaIssue.InvalidValue({ message: `No paragraphKashidaWidth for [${lower}, ${upper}]` })),
                }),
            ),
        ),
    }),
);

const spacing = Schema.Struct(Struct.Record(Array.flatMap(Record.values(SPACING), Record.values), percent)).pipe(
    Schema.decodeTo(Schema.toType(ParagraphStyle.fields.spacing), {
        decode: SchemaGetter.transform((members) => Record.map(SPACING, (bounds) => Record.map(bounds, (member) => members[member]))),
        encode: SchemaGetter.transform((values) => Record.collect(SPACING, (axis, bounds) => Struct.renameKeys(values[axis], bounds)).reduce((all, each) => Struct.assign(all, each))),
    }),
);

const numberingSystem = Schema.Struct({ digitsType: Schema.Literals(Struct.keys(NUMBERING_SYSTEMS)) }).pipe(
    Schema.decodeTo(Schema.toType(CharacterStyle.fields.numberingSystem), {
        decode: SchemaGetter.transform(({ digitsType }) => Option.flatMap(Option.fromNullOr(NUMBERING_SYSTEMS[digitsType]), Digits.of)),
        encode: SchemaGetter.transformEffect(flow(Option.map(Struct.get('system')), Option.getOrNull, (digits) => Effect.all({ digitsType: findMember(NUMBERING_SYSTEMS, Equal.equals(digits), `No digitsType member for ${digits}`) }))),
    }),
);

const glyphs = Schema.Struct({
    otfStylisticSets: Schema.Int,
    ...Record.map(FEATURE_FLAGS, () => Schema.Boolean),
    capitalization: Schema.Literals(Struct.keys(CAPITALIZATIONS)),
    position: Schema.Literals(Struct.keys(POSITIONS)),
    otfFigureStyle: Schema.Literals(Struct.keys(FIGURE_STYLES)),
    opentypeFeatures: Schema.Tuple([Schema.String, Schema.Finite]).pipe(Schema.Array, Schema.optionalKey),
}).pipe(
    Schema.decodeTo(Schema.toType(Glyphs), {
        decode: SchemaGetter.transform(({ otfStylisticSets, opentypeFeatures = [], capitalization, position, otfFigureStyle, ...flags }) => ({
            caps: CAPITALIZATIONS[capitalization].caps,
            position: POSITIONS[position].position,
            transform: { case: CAPITALIZATIONS[capitalization].case, fullWidth: false, fullSizeKana: false },
            features: {
                ...Record.fromIterableWith([...stylisticSets.filter((_, bit) => Math.floor(otfStylisticSets / 2 ** bit) % 2 === 1), ...CAPITALIZATIONS[capitalization].tags, ...POSITIONS[position].tags, ...FIGURE_STYLES[otfFigureStyle]], (tag) => [tag, 1]),
                ...Record.mapEntries(FEATURE_FLAGS, (tag, flag) => [tag, Number.Number(flags[flag])]),
                ...Record.fromEntries(opentypeFeatures),
            },
        })),
        encode: SchemaGetter.transformEffect(({ caps, position, transform, features }) => {
            const enabled = isFlagged(features);
            const members = Effect.all({
                capitalization: findMember(
                    CAPITALIZATIONS,
                    (row) => Equal.equals(transform, { case: row.case, fullWidth: false, fullSizeKana: false }) && (row.caps === caps || (row.case !== 'none' && CAPS.some((small) => small.caps === caps && small.tags.every(enabled)))),
                    `No capitalization member for ${caps} with ${transform.case}`,
                ),
                position: findMember(POSITIONS, (row) => row.position === position && row.tags.every(enabled), `No position member for ${position}`),
                otfFigureStyle: findMember(FIGURE_STYLES, (tags) => tags.every(enabled), 'No otfFigureStyle member for the chosen features'),
            });
            return Effect.map(members, (glyphMembers) => {
                const covered = new Set<string>([...stylisticSets, ...Record.values(FEATURE_FLAGS), ...CAPITALIZATIONS[glyphMembers.capitalization].tags, ...POSITIONS[glyphMembers.position].tags, ...FIGURE_STYLES[glyphMembers.otfFigureStyle]]);
                return {
                    otfStylisticSets: Number.sumAll(stylisticSets.map((tag, bit) => Number.Number(enabled(tag)) * 2 ** bit)),
                    ...Record.map(FEATURE_FLAGS, enabled),
                    ...glyphMembers,
                    ...Record.getSomes({ opentypeFeatures: Option.liftPredicate(Record.toEntries(Record.filter(features, (_, tag) => !covered.has(tag))), Array.isReadonlyArrayNonEmpty) }),
                };
            });
        }),
    }),
);

const marks = Schema.Struct(Struct.Record(['x', 'y'], thousandths)).pipe(Schema.encodeKeys({ x: 'xOffsetDiacritic', y: 'yOffsetDiacritic' } as const satisfies Record<'x' | 'y', keyof TextDefault>));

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
        ...Struct.pick(CharacterStyle.fields, ['direction', 'numberingSystem']),
        ...Glyphs.fields,
        ...Struct.pick(CharacterStyle.fields, ['marks', 'leading']),
    }),
}) {
    static readonly AlignmentContext = AlignmentContext;

    static readonly glyphs = Struct.keys(Glyphs.fields);
    static readonly kashidaWidths = kashidaWidths;
    static readonly stylisticSets = stylisticSets;

    static readonly codecFor = ({ paragraphDirection, side = 'SINGLE_SIDED' }: typeof AlignmentContext.Type) => codecs[paragraphDirection][SPINE_TO_FORE[side]];
    static readonly decodeIncrement = Schema.decodeEffect(thousandths);
    static readonly encodeDeltas = Schema.encodeEffect(Schema.Struct({ kerning: thousandths, tracking: thousandths, baselineShift: Schema.Finite, marks }));

    static readonly mergeGlyphs = (current: Glyphs, change: typeof CharacterStyle.Partial.Type, merged: Glyphs): Glyphs => {
        const mentioned = new Set(Struct.keys(change.features ?? {}));
        const caps = !('caps' in change) && CAPS.some(({ tags }) => tags.some((tag) => mentioned.has(tag))) ? (CAPS.find(({ tags }) => tags.every(isFlagged(merged.features)))?.caps ?? 'normal') : merged.caps;
        const replaced = new Set<string>([...(caps === current.caps ? [] : CAPS.flatMap(({ tags }) => tags)), ...(merged.position === current.position ? [] : Record.values(POSITIONS).flatMap(({ tags }) => tags))].filter((tag) => !mentioned.has(tag)));
        const added = caps === current.caps ? [] : CAPS.filter((small) => small.caps === caps).flatMap(({ tags }) => tags);
        return { ...merged, caps, features: { ...Record.filter(merged.features, (_, tag) => !replaced.has(tag)), ...Record.fromIterableWith(added, (tag) => [tag, 1]) } };
    };

    toJSON() {
        return Option.getOrUndefined(encodeSettings(this));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeSettings = Schema.encodeOption(Schema.toCodecJson(TextSettings));

const isFlagged = (features: Glyphs['features']) => (tag: string) => (features[tag] ?? 0) > 0;

const findMember = <K extends string, V>(table: Record.ReadonlyRecord<K, V>, matches: Predicate.Predicate<V>, message: string) =>
    Effect.fromOption(
        Option.map(Record.findFirst(table, matches), ([member]) => member),
        () => new SchemaIssue.InvalidValue({ message }),
    );

const sections = (paragraphDirection: TextDirection, binding: TextDirection) => {
    const [left, right] = TextDirection.toVisual(paragraphDirection, 'start' as const, 'end' as const);
    const [spine, fore] = TextDirection.toVisual(binding, left, right);
    const sides = { left, center: 'center', right, justified: 'justified', spine, fore } as const;
    const justifications = Record.map(ALIGNMENTS, ({ _tag, edge }) => ({ _tag, side: sides[edge] }));
    const equivalents: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>> = { digitsType: NUMBERING_SYSTEMS, paragraphJustification: KASHIDA_JUSTIFICATIONS, justification: justifications, otfFigureStyle: FIGURE_STYLES };
    const alignment = alignmentMembers.pipe(
        Schema.decodeTo(Schema.toType(ParagraphStyle.fields.alignment), {
            decode: SchemaGetter.transform(({ justification, singleWordJustification = 'FULLY_JUSTIFIED' }) => {
                const { _tag, edge } = ALIGNMENTS[justification];
                return _tag === 'Aligned' ? { _tag, side: sides[edge] } : { _tag, last: sides[edge], single: sides[SINGLE_WORD_ALIGNMENTS[singleWordJustification]] };
            }),
            encode: SchemaGetter.transformEffect(
                ParagraphStyle.Alignment.match({
                    Aligned: (aligned) => Effect.all({ justification: findMember(justifications, Equal.equals(aligned), `No justification member for ${aligned._tag} ${aligned.side}`) }),
                    Justified: ({ _tag, last, single }) =>
                        Effect.all({ justification: findMember(justifications, Equal.equals({ _tag, side: last }), `No justification member for ${_tag} ${last}`), singleWordJustification: findMember(SINGLE_WORD_ALIGNMENTS, (word) => sides[word] === single, `No singleWordJustification member for ${single}`) }),
                }),
            ),
        }),
    );
    const schema = Schema.Struct({ ...hostSettings, paragraph: hostSettings.paragraph.mapFields(Struct.assign({ alignment })) });
    const { paragraph, character, preferences } = schema.fields;
    const encode = Schema.encodeEffect(Schema.Struct({ paragraph: paragraph.mapFields(Struct.map(Schema.optionalKey)), character: character.mapFields(Struct.map(Schema.optionalKey)), preferences: preferences.mapFields(Struct.map(Schema.optionalKey)) }));
    return { equivalents, schema, encode, decode: Schema.decodeEffect(schema), stored: Schema.toEncoded(schema) };
};

const directions = Struct.Record(TextDirection.literals, undefined);
const codecs = Record.map(directions, (_, paragraph) => Record.map(directions, (_direction, binding) => sections(paragraph, binding)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextSettings };
