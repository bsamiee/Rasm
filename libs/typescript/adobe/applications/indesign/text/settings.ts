import { Digits } from '@rasm/format/digits';
import type { ObjectModelError } from '@rasm/object-model/errors';
import type { SearchError } from '@rasm/search/errors';
import { CharacterStyle } from '@rasm/typography/style/character';
import { ParagraphStyle } from '@rasm/typography/style/paragraph';
import { Direction } from '@rasm/typography/text/direction';
import type { Capitalization, CharacterDirectionOptions, DigitsTypeOptions, InDesignDOMObject, Justification, KashidasOptions, Leading, OTFFigureStyle, PageSideOptions, ParagraphDirectionOptions, ParagraphJustificationOptions, Position, SingleWordJustification, Text, TextDefault } from 'adobe:indesign';
import { Array, Effect, Equal, flow, identity, Match, Number, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';

// --- [TYPES] ---------------------------------------------------------------------------

type MemberName<E> = Extract<keyof E, Uppercase<string>>;
type Sides = ReturnType<typeof sides>;
type Placed = InDesignDOMObject<unknown> & Pick<TextDefault, 'paragraphDirection'>;
type Change = {
    readonly paragraph?: Pick<typeof ParagraphStyle.Partial.Type, keyof Settings['paragraph']>;
    readonly character?: Pick<typeof CharacterStyle.Partial.Type, keyof Settings['character']>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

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
} as const satisfies Record<MemberName<typeof Justification>, { readonly _tag: ParagraphStyle['alignment']['_tag']; readonly edge: keyof Sides }>;
const SINGLE_WORDS = { LEFT_ALIGN: 'left', CENTER_ALIGN: 'center', RIGHT_ALIGN: 'right', FULLY_JUSTIFIED: 'justified' } as const satisfies Record<MemberName<typeof SingleWordJustification>, keyof Sides>;
const SPINES = { LEFT_HAND: 'right', RIGHT_HAND: 'left', SINGLE_SIDED: 'left' } as const satisfies Record<MemberName<typeof PageSideOptions>, 'left' | 'right'>;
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
const FEATURE_MEMBERS: Readonly<Record<keyof Pick<TextDefault, 'capitalization' | 'otfFigureStyle' | 'position'>, Record.ReadonlyRecord<string, readonly string[]>>> = {
    capitalization: { CAP_TO_SMALL_CAP: ['c2sc', 'smcp'], SMALL_CAPS: ['smcp'], NORMAL: [], ALL_CAPS: [], LOWER_CASE: [] } satisfies Record<MemberName<typeof Capitalization>, readonly string[]>,
    otfFigureStyle: { TABULAR_LINING: ['tnum', 'lnum'], PROPORTIONAL_OLDSTYLE: ['pnum', 'onum'], PROPORTIONAL_LINING: ['pnum', 'lnum'], TABULAR_OLDSTYLE: ['tnum', 'onum'], DEFAULT_VALUE: [] } satisfies Record<MemberName<typeof OTFFigureStyle>, readonly string[]>,
    position: { OT_SUPERSCRIPT: ['sups'], OT_SUBSCRIPT: ['subs'], OT_NUMERATOR: ['numr'], OT_DENOMINATOR: ['dnom'], NORMAL: [], SUPERSCRIPT: [], SUBSCRIPT: [] } satisfies Record<MemberName<typeof Position>, readonly string[]>,
};
const SPACING = Record.map({ word: 'WordSpacing', letter: 'LetterSpacing', glyph: 'GlyphScaling' } as const, (suffix) => Record.map({ min: 'minimum', desired: 'desired', max: 'maximum' } as const, (prefix) => `${prefix}${suffix}` as const)) satisfies Record.ReadonlyRecord<
    string,
    Record.ReadonlyRecord<string, keyof TextDefault>
>;

// --- [MODELS] --------------------------------------------------------------------------

class Settings extends Schema.Class<Settings, { readonly brand: unique symbol }>('Settings')({
    paragraph: Schema.Struct(Struct.pick(ParagraphStyle.fields, ['direction', 'alignment', 'spacing', 'kashida', 'space'])),
    character: Schema.Struct(Struct.pick(CharacterStyle.fields, ['size', 'smallCapScale', 'direction', 'numberingSystem', 'features', 'marks', 'leading'])),
}) {
    toJSON() {
        return Option.getOrUndefined(Schema.encodeOption(Schema.toCodecJson(Settings))(this));
    }
}
const { thousandths, percent } = Record.map({ thousandths: 1000, percent: 100 }, (factor) => Schema.Finite.pipe(Schema.decodeTo(Schema.Finite, SchemaTransformation.transform({ decode: (value: number) => value / factor, encode: (value: number) => value * factor }))));
const DirectionMember = Schema.Literals(['LEFT_TO_RIGHT_DIRECTION', 'RIGHT_TO_LEFT_DIRECTION'] as const satisfies readonly MemberName<typeof ParagraphDirectionOptions>[]).transform(['LTR', 'RTL']);
class Placement extends Schema.Opaque<Placement>()(Schema.Struct({ paragraphDirection: DirectionMember, side: Schema.optionalKey(Schema.Literals(Struct.keys(SPINES))) })) {}
const alignmentMembers = Schema.Struct({ justification: Schema.Literals(Struct.keys(ALIGNMENTS)), singleWordJustification: Schema.optionalKey(Schema.Literals(Struct.keys(SINGLE_WORDS))) });
const numberingSystem = Schema.Struct({ digitsType: Schema.Literals(Struct.keys(NUMBERING)) }).pipe(
    Schema.decodeTo(Schema.toType(CharacterStyle.fields.numberingSystem), {
        decode: SchemaGetter.transform(({ digitsType }) => Option.flatMap(Option.fromNullOr(NUMBERING[digitsType]), Digits.of)),
        encode: SchemaGetter.transformEffect((system) => {
            const digits = system.pipe(Option.map(Struct.get('system')), Option.getOrNull);
            return Effect.map(inverse(NUMBERING, Equal.equals(digits), { actual: system, message: `No digitsType member for ${digits}` }), ([digitsType]) => ({ digitsType }));
        }),
    }),
);
const kashidaWidth = Schema.Literals(Record.values(kashidaWidths));
const elongate = Effect.fnUntraced(function* (elongation: Exclude<ParagraphStyle['kashida'], { readonly _tag: 'None' }>) {
    const width = Option.filter(Option.liftPredicate(elongation.lower, Schema.is(kashidaWidth)), (lower) => lower === elongation.upper);
    const paragraphKashidaWidth = yield* Effect.fromOption(width, () => new SchemaIssue.InvalidValue({ message: `No paragraphKashidaWidth for [${elongation.lower}, ${elongation.upper}]` }, elongation));
    const [paragraphJustification] = yield* inverse(JUSTIFICATIONS, (row) => Predicate.isTagged(row, elongation._tag) && row.fractional === elongation.fractional, {
        actual: elongation,
        message: elongation.fractional ? `No paragraphJustification for ${elongation._tag} fractional` : `No paragraphJustification for ${elongation._tag}`,
    });
    return { kashidas: 'DEFAULT_KASHIDAS' as const, paragraphJustification, paragraphKashidaWidth };
});
const kashida = Schema.Struct({ kashidas: Schema.Literals(['DEFAULT_KASHIDAS', 'KASHIDAS_OFF'] satisfies MemberName<typeof KashidasOptions>[]), paragraphJustification: Schema.optionalKey(Schema.Literals(Struct.keys(JUSTIFICATIONS))), paragraphKashidaWidth: kashidaWidth }).pipe(
    Schema.decodeTo(Schema.toType(ParagraphStyle.fields.kashida), {
        decode: SchemaGetter.transform(({ kashidas, paragraphJustification = 'DEFAULT_JUSTIFICATION', paragraphKashidaWidth }) =>
            kashidas === 'KASHIDAS_OFF' || paragraphKashidaWidth === kashidaWidths.None
                ? ParagraphStyle.fields.kashida.schema.cases.None.make({})
                : ParagraphStyle.fields.kashida.schema.cases[JUSTIFICATIONS[paragraphJustification]._tag].make({ fractional: JUSTIFICATIONS[paragraphJustification].fractional, lower: paragraphKashidaWidth, upper: paragraphKashidaWidth }),
        ),
        encode: SchemaGetter.transformEffect(Match.valueTags({ None: () => Effect.succeed({ kashidas: 'KASHIDAS_OFF' as const, paragraphKashidaWidth: kashidaWidths.None }), Tatweel: elongate, Stretched: elongate })),
    }),
);
const marks = Schema.Struct(Struct.Record(['x', 'y'], thousandths)).pipe(Schema.encodeKeys({ x: 'xOffsetDiacritic', y: 'yOffsetDiacritic' } as const satisfies Record<'x' | 'y', keyof TextDefault>));
const features = Schema.Struct({
    otfStylisticSets: Schema.Int,
    ...Record.map(FEATURE_FLAGS, () => Schema.Boolean),
    ...Record.map(FEATURE_MEMBERS, (table) => Schema.Literals(Record.keys(table))),
    opentypeFeatures: Schema.Tuple([Schema.String, Schema.Finite]).pipe(Schema.Array, Schema.optionalKey),
}).pipe(
    Schema.decodeTo(Schema.toType(CharacterStyle.fields.features), {
        decode: SchemaGetter.transform(({ otfStylisticSets, opentypeFeatures = [], ...held }) => {
            const applied = [...InDesign.stylisticSets.filter((_, bit) => Math.floor(otfStylisticSets / 2 ** bit) % 2 === 1), ...Record.collect(FEATURE_MEMBERS, (name, table) => Option.getOrElse(Record.get(table, held[name]), Array.empty)).flat()];
            return Record.fromEntries([...applied.map((tag) => [tag, 1] as const), ...Record.collect(FEATURE_FLAGS, (flag, tag) => [tag, held[flag] ? 1 : 0] as const), ...opentypeFeatures]);
        }),
        encode: SchemaGetter.transformEffect(
            Effect.fnUntraced(function* (chosen: CharacterStyle['features']) {
                const isFlagged = (tag: string) => Option.exists(Record.get(chosen, tag), Number.isGreaterThan(0));
                const members = yield* Effect.all(Record.map(FEATURE_MEMBERS, (table, name) => inverse(table, (tags) => tags.every(isFlagged), { actual: chosen, message: `No ${name} member for the chosen features` })));
                const owned = new Set<string>([...InDesign.stylisticSets, ...Record.values(FEATURE_FLAGS), ...Record.collect(members, (_, [, tags]) => tags).flat()]);
                const opentypeFeatures = Record.toEntries(Record.filter(chosen, (_, tag) => !owned.has(tag)));
                return { otfStylisticSets: Number.sumAll(InDesign.stylisticSets.map((tag, bit) => (isFlagged(tag) ? 2 ** bit : 0))), ...Record.map(FEATURE_FLAGS, isFlagged), ...Record.map(members, ([member]) => member), ...(Array.isReadonlyArrayNonEmpty(opentypeFeatures) ? { opentypeFeatures } : {}) };
            }),
        ),
    }),
);
const spacing = Schema.Struct(Struct.Record(Array.flatMap(Record.values(SPACING), Record.values), percent)).pipe(
    Schema.decodeTo(Schema.toType(ParagraphStyle.fields.spacing), {
        decode: SchemaGetter.transform((members) => Record.map(SPACING, (bounds) => Record.map(bounds, (member) => members[member]))),
        encode: SchemaGetter.transform((values) => Record.collect(SPACING, (axis, bounds) => Struct.renameKeys(values[axis], bounds)).reduce((all, each) => Record.union(all, each, identity))),
    }),
);
class TextSettings extends Schema.Class<TextSettings, { readonly brand: unique symbol }>('TextSettings')({
    paragraph: Schema.Struct({
        direction: Schema.Struct({ paragraphDirection: Schema.optionalKey(DirectionMember) }).pipe(
            Schema.decodeTo(Schema.toType(ParagraphStyle.fields.direction), {
                decode: SchemaGetter.transform(flow(Struct.get('paragraphDirection'), Option.fromUndefinedOr)),
                encode: SchemaGetter.transformEffect((direction) => Option.match(direction, { onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ message: 'No paragraphDirection member for the first strong character' }, direction)), onSome: (paragraphDirection) => Effect.succeed({ paragraphDirection }) })),
            }),
        ),
        kashida,
        spacing,
        space: ParagraphStyle.fields.space.schema.pipe(Schema.encodeKeys({ before: 'spaceBefore', after: 'spaceAfter' } as const satisfies Record<'before' | 'after', keyof TextDefault>)),
    }),
    character: Schema.Struct({
        size: Schema.Struct({ pointSize: Schema.toType(CharacterStyle.fields.size) }).pipe(Schema.decodeTo(Schema.toType(CharacterStyle.fields.size), { decode: SchemaGetter.transform(Struct.get('pointSize')), encode: SchemaGetter.transform((pointSize) => ({ pointSize })) })),
        direction: Schema.Struct({ characterDirection: Schema.Union([DirectionMember, Schema.Literal('DEFAULT_DIRECTION' satisfies MemberName<typeof CharacterDirectionOptions>)]) }).pipe(
            Schema.decodeTo(Schema.toType(CharacterStyle.fields.direction), {
                decode: SchemaGetter.transform(flow(Struct.get('characterDirection'), Option.liftPredicate(Schema.is(Direction)))),
                encode: SchemaGetter.transform((direction) => ({ characterDirection: Option.getOrElse(direction, () => 'DEFAULT_DIRECTION' as const) })),
            }),
        ),
        numberingSystem,
        features,
        marks,
        leading: Schema.Union([Schema.Struct({ leading: Schema.Literal('AUTO' satisfies MemberName<typeof Leading>), autoLeading: percent }), Schema.Struct({ leading: Schema.Finite })]).pipe(
            Schema.decodeTo(Schema.toType(CharacterStyle.fields.leading), {
                decode: SchemaGetter.transform((line) => (line.leading === 'AUTO' ? { _tag: 'Auto' as const, ratio: line.autoLeading } : { _tag: 'Fixed' as const, length: line.leading })),
                encode: SchemaGetter.transformEffect((height) =>
                    Match.valueTags(height, {
                        Auto: ({ ratio }) => Effect.succeed({ leading: 'AUTO' as const, autoLeading: ratio }),
                        Fixed: ({ length }) => Effect.succeed({ leading: length }),
                        Normal: () => Effect.fail(new SchemaIssue.InvalidValue({ message: 'No leading member for Normal' }, height)),
                        Extents: ({ ratio }) => Effect.fail(new SchemaIssue.InvalidValue({ message: `No leading member for Extents ${ratio}` }, height)),
                    }),
                ),
            }),
        ),
    }),
    preferences: Schema.Struct({
        smallCapScale: Schema.Struct({ smallCap: percent }).pipe(
            Schema.decodeTo(Schema.toType(CharacterStyle.fields.smallCapScale), {
                decode: SchemaGetter.transform(Struct.get('smallCap')),
                encode: SchemaGetter.transformEffect((scale) => Effect.fail(new SchemaIssue.InvalidValue({ message: `No smallCap member for ${scale} per text: Small Cap is a document preference InDesign cannot set per text` }, scale))),
            }),
        ),
    }),
}) {
    static readonly Settings = Settings;
    static readonly kashidaWidths = kashidaWidths;
    static readonly thousandths = thousandths;
    static readonly read: (target: Placed) => Effect.Effect<Settings, ObjectModelError, InDesign> = (target) =>
        placement(target).pipe(
            Effect.flatMap((placed) => readSettings(target, placed)),
            Effect.map(({ settings }) => settings),
        );
    static readonly write: (target: Text | TextDefault, change: Change) => Effect.Effect<readonly string[], ObjectModelError | Schema.SchemaError | SearchError, InDesign> = Effect.fnUntraced(function* (target: Text | TextDefault, change: Change) {
        const { paragraph = {}, character = {} } = change;
        const placed = yield* placement(target);
        const { held, settings } = yield* readSettings(target, placed);
        const merged = yield* Effect.all({ paragraph: ParagraphStyle.merge(ParagraphStyle.make(settings.paragraph), paragraph), character: CharacterStyle.merge(CharacterStyle.make(settings.character), character) });
        const { meanings, schema } = sections({ ...placed, paragraphDirection: Option.getOrElse(merged.paragraph.direction, () => placed.paragraphDirection) });
        const encoded = yield* Schema.encodeEffect(Schema.Struct({ paragraph: schema.fields.paragraph.mapFields(Struct.map(Schema.optionalKey)), character: schema.fields.character.mapFields(Struct.map(Schema.optionalKey)), preferences: schema.fields.preferences.mapFields(Struct.map(Schema.optionalKey)) }))({
            paragraph: Struct.pick(merged.paragraph, [...Struct.keys(paragraph), ...('direction' in paragraph ? (['alignment'] as const) : [])]),
            character: Struct.pick({ ...merged.character, features: { ...Record.map(Record.fromEntries(held.character.features.opentypeFeatures ?? []), () => 0), ...merged.character.features } }, Struct.keys(character)),
            preferences: Record.filter(Struct.pick(merged.character, Struct.keys(schema.fields.preferences.fields)), (value, field) => !Equal.equals(value, settings.character[field])),
        });
        const current = flatten(held);
        return yield* yield* Properties.write(
            target,
            Record.map(flatten(encoded), (member, name) => {
                const kept = current[name];
                return Predicate.isString(member) && Predicate.isString(kept) && Option.exists(Record.get(meanings, name), (table) => Equal.equals(Record.get(table, member), Record.get(table, kept))) ? kept : member;
            }),
        );
    });
    static readonly change = (target: Text | TextDefault, change: Change) =>
        Effect.andThen(
            InDesign.commit(
                `Set ${Struct.keys(change)
                    .flatMap((group) => Struct.keys(change[group] ?? {}).map((field) => `${group} ${field}`))
                    .join(', ')} of ${target.toSpecifier()}`,
                TextSettings.write(target, change),
            ),
            TextSettings.read(target),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flatten = (grouped: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>>>): Record.ReadonlyRecord<string, unknown> => Record.fromEntries(Record.values(grouped).flatMap((group) => Record.values(group).flatMap(Record.toEntries)));
const inverse = <K extends string, V>(table: Readonly<Record<K, V>>, wanted: (row: V) => boolean, { actual, message }: { readonly actual: unknown; readonly message: string }) => Effect.fromOption(Record.findFirst(table, wanted), () => new SchemaIssue.InvalidValue({ message }, actual));
const sides = (paragraph: Placement['paragraphDirection'], spine: (typeof SPINES)[keyof typeof SPINES]) => {
    const toward = (edge: 'left' | 'right'): Exclude<ReturnType<ParagraphStyle['lineAlignment']>, 'center' | 'justified'> => (edge === (paragraph === 'LTR' ? 'left' : 'right') ? 'start' : 'end');
    return { left: toward('left'), center: 'center', right: toward('right'), justified: 'justified', spine: toward(spine), fore: toward(spine === 'left' ? 'right' : 'left') } as const;
};
const sections = ({ paragraphDirection, side = 'SINGLE_SIDED' }: Placement) => {
    const sided = sides(paragraphDirection, SPINES[side]);
    const meanings: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>> = {
        digitsType: NUMBERING,
        paragraphJustification: JUSTIFICATIONS,
        justification: Record.map(ALIGNMENTS, ({ _tag, edge }) => ({ _tag, side: sided[edge] })),
        ...FEATURE_MEMBERS,
    };
    return {
        meanings,
        schema: TextSettings.mapFields((fields) =>
            Struct.evolve(fields, {
                paragraph: (group) =>
                    group.mapFields(
                        Struct.assign({
                            alignment: alignmentMembers.pipe(
                                Schema.decodeTo(Schema.toType(ParagraphStyle.fields.alignment), {
                                    decode: SchemaGetter.transform(({ justification, singleWordJustification = 'FULLY_JUSTIFIED' }) =>
                                        Match.valueTags(ALIGNMENTS[justification], { Aligned: ({ _tag, edge }) => ({ _tag, side: sided[edge] }), Justified: ({ _tag, edge }) => ({ _tag, last: sided[edge], single: sided[SINGLE_WORDS[singleWordJustification]] }) }),
                                    ),
                                    encode: SchemaGetter.transformEffect(
                                        Effect.fnUntraced(function* (aligned: ParagraphStyle['alignment']) {
                                            const { side: edge, single } = Match.valueTags(aligned, {
                                                Aligned: (each) => ({ side: each.side, single: Effect.succeed({}) }),
                                                Justified: (each) => ({
                                                    side: each.last,
                                                    single: inverse(SINGLE_WORDS, (word) => sided[word] === each.single, { actual: aligned, message: `No singleWordJustification member for ${each.single}` }).pipe(Effect.map(([singleWordJustification]) => ({ singleWordJustification }))),
                                                }),
                                            });
                                            const [justification] = yield* inverse(ALIGNMENTS, (row) => Predicate.isTagged(row, aligned._tag) && sided[row.edge] === edge, { actual: aligned, message: `No justification member for ${aligned._tag} ${edge}` });
                                            return { justification, ...(yield* single) };
                                        }),
                                    ),
                                }),
                            ),
                        }),
                    ),
            }),
        ),
    };
};
const placement = (target: Placed) =>
    Properties.pick(Placement, target, () =>
        Record.getSomes({
            side: (InDesign.text(target) ? Array.head(target.parentTextFrames) : Option.none()).pipe(
                Option.flatMap((holder) => Option.fromNullishOr(InDesign.item(holder) ? holder.parentPage : holder.parent.parentPage)),
                Option.map(Struct.get('side')),
            ),
        }),
    );
const readSettings = Effect.fnUntraced(function* (target: Placed, placed: Placement) {
    const [{ schema }, { app }] = [sections(placed), yield* InDesign];
    const holders = { paragraph: target, character: target, preferences: Option.getOrElse(InDesign.owner(target), () => app).textPreferences };
    const held = yield* Properties.read(Schema.toEncoded(schema), `settings of ${target.toSpecifier()}`, () => Record.map(schema.fields, ({ fields }: { readonly fields: Record.ReadonlyRecord<string, Schema.Top> }, group) => Record.map(fields, (row) => Properties.picked(row, holders[group]))));
    const { preferences, ...settings } = yield* Effect.orDie(Schema.decodeEffect(schema)(held));
    return { held, settings: Settings.make({ ...settings, character: { ...settings.character, ...preferences } }) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Settings, TextSettings };
