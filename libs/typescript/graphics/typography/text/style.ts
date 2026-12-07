import { Digits } from '@rasm/format/digits';
import { Array, Effect, flow, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
import { JoiningGroup } from 'icu';
import { Tag } from '#/font/tag';
import { ArabicJoins } from '#/script-families/perso-arabic/joins';
import { ScriptFamily } from '#/script-families/script-family';
import { Direction } from '#/text/direction';

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const Rank = Schema.Natural.annotate({ description: 'Lower ranks take slack first, equal ranks share it by capacity' });
const LineAlignment = Schema.Literals(['start', 'center', 'end', 'justified']);
const Alignment = Schema.TaggedUnion({
    Aligned: { side: LineAlignment.pick(['start', 'center', 'end']) },
    Justified: {
        last: LineAlignment.annotate({ description: 'Last line alignment, justified fills the measure' }).pipe(Schema.withConstructorDefault(Effect.succeed('start'))),
        single: LineAlignment.annotate({ description: 'Alignment of a justified line holding one word' }).pipe(Schema.withConstructorDefault(Effect.succeed('justified'))),
    },
});
const Spacing = Schema.Struct(
    Record.map({ word: 1, letter: 0, glyph: 1 }, (value) =>
        Schema.Struct(Struct.Record(['min', 'desired', 'max'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(value)))))
            .check(Schema.makeFilter(({ min, desired, max }) => Number.between(desired, { minimum: min, maximum: max }), { expected: 'min <= desired <= max' }))
            .pipe(Schema.withConstructorDefault(Effect.succeed(Struct.Record(['min', 'desired', 'max'], value)))),
    ),
);
const Height = Schema.TaggedUnion({
    Auto: { ratio: Positive.annotate({ description: 'Line height over largest point size on the line' }).pipe(Schema.withConstructorDefault(Effect.succeed(1.2))) },
    Fixed: { em: Positive.annotate({ description: 'Baseline to baseline distance in em' }) },
    Extents: { ratio: Positive.annotate({ description: 'Ratio over prior line descent plus current line ascent, marks included' }).pipe(Schema.withConstructorDefault(Effect.succeed(1))) },
});
const Leading = Schema.Struct({
    height: Height.pipe(Schema.withConstructorDefault(Effect.succeed(Height.cases.Auto.make({})))),
    ...Struct.Record(
        ['before', 'after'],
        Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))
            .annotate({ description: 'Paragraph space in em, dropped at a column edge' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    ),
});
const Ranks = Schema.Struct({
    ...Record.map({ word: 0, alternates: 1, letter: 9, glyph: 10 }, (rank) => Rank.pipe(Schema.withConstructorDefault(Effect.succeed(rank)))),
    words: Schema.Record(ScriptFamily, Schema.optionalKey(Rank))
        .annotate({ description: 'Word space rank per script family in place of word' })
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
});
const MarkOffsets = Schema.Struct({
    x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    y: Schema.Finite.annotate({ description: 'Em away from base, down for marks below base' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
});
const Groups = Schema.Struct({
    groups: Schema.Array(ArabicJoins.Group),
    except: Schema.Boolean.annotate({ description: 'Every joining group outside listed groups' }).pipe(Schema.withConstructorDefault(Effect.succeed(false))),
});
const among = (...groups: readonly JoiningGroup[]) => Option.some(Groups.make({ groups }));
const Next = Schema.TaggedUnion({ End: {}, Letter: { groups: Schema.OptionFromOptionalKey(Groups).pipe(Schema.withConstructorDefault(Effect.succeedNone)) } }).annotate({
    description: 'Letter following pair in the join, End when pair closes join',
});
const Place = Schema.Struct({
    rank: Rank,
    stage: Schema.Literals(['text', 'line'])
        .annotate({ description: 'text elongates before line breaking and reflows lines, line fits slack after line breaking' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('line'))),
    ...Struct.Record(['before', 'after'], Schema.OptionFromOptionalKey(Groups.annotate({ description: 'Letter beside the place, any when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    next: Schema.OptionFromOptionalKey(Next).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
});
const Elongated = {
    lower: Count.annotate({ description: 'Minimum nuqta per place, target at text stage' }),
    upper: Count.annotate({ description: 'Maximum nuqta per place' }),
    fractional: Schema.Boolean.annotate({ description: 'Tatweels narrow to the exact length, whole tatweels when false' }).pipe(Schema.withConstructorDefault(Effect.succeed(false))),
    places: Schema.Array(Place)
        .annotate({ description: 'Each word elongates at its lowest-rank matching letter pair, naskh places when absent' })
        .pipe(
            Schema.withConstructorDefault(
                Effect.sync(() => {
                    const notYeh = Option.some(Groups.make({ groups: [JoiningGroup.Yeh, JoiningGroup.FarsiYeh], except: true }));
                    const end = Option.some(Next.cases.End.make({}));
                    return [
                        { rank: 2, after: among(JoiningGroup.NoJoiningGroup) },
                        { rank: 3, before: among(JoiningGroup.Seen) },
                        { rank: 3, before: among(JoiningGroup.Sad), after: notYeh },
                        { rank: 3, before: among(JoiningGroup.Sad), next: Option.some(Next.cases.Letter.make({})) },
                        { rank: 4, after: among(JoiningGroup.TehMarbuta, JoiningGroup.Heh, JoiningGroup.Dal), next: end },
                        { rank: 5, after: among(JoiningGroup.Alef, JoiningGroup.Tah, JoiningGroup.Lam, JoiningGroup.Kaf, JoiningGroup.Gaf), next: end },
                        { rank: 6, after: among(JoiningGroup.Beh), next: Option.some(Next.cases.Letter.make({ groups: among(JoiningGroup.Reh, JoiningGroup.Yeh, JoiningGroup.FarsiYeh) })) },
                        { rank: 7, after: among(JoiningGroup.Waw, JoiningGroup.Ain, JoiningGroup.Qaf, JoiningGroup.Feh), next: end },
                        { rank: 8, after: notYeh, next: end },
                    ].map((row) => Place.make(row));
                }),
            ),
        ),
    limit: Schema.OptionFromOptionalKey(Count.annotate({ description: 'Most places per run at text stage, per run and rank at line stage, every fitting place when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
};
const Kashida = Schema.TaggedUnion({ None: {}, Tatweel: Elongated, Stretched: Elongated })
    .annotate({ description: 'Tatweel elongates by tatweel characters, Stretched by jalt alternates, then tatweels' })
    .check(Schema.makeFilter((kashida) => kashida._tag === 'None' || kashida.lower <= kashida.upper, { expected: 'lower <= upper' }))
    .pipe((schema) => Object.assign(schema, { elongated: schema.isAnyOf(['Tatweel', 'Stretched']) }));

class Partial extends Schema.Opaque<Partial>()(
    Schema.Struct({
        direction: Schema.OptionFromNullOr(Direction.annotate({ description: 'Bidi base level, first strong character of each paragraph when null' })),
        numberingSystem: Schema.OptionFromNullOr(Digits.System),
        alignment: Alignment,
        leading: Leading.mapFields(Struct.map(Schema.optionalKey)),
        justification: Ranks.mapFields(flow(Struct.assign({ words: Schema.Record(ScriptFamily, Rank.pipe(Schema.NullOr, Schema.optionalKey)) }), Struct.map(Schema.optionalKey))),
        marks: MarkOffsets.mapFields(Struct.map(Schema.optionalKey)),
        features: Schema.Record(Tag, Schema.NullOr(Schema.Natural)),
        spacing: Schema.Struct(Record.map(Spacing.fields, (range) => Schema.optionalKey(range.schema.mapFields(Struct.map(Schema.optionalKey))))).annotate({ description: 'Word and letter ratios of space advance, letter added between letters, glyph ratio of glyph width' }),
        kashida: Kashida,
    })
        .mapFields(Struct.map(Schema.optionalKey))
        .annotate({ description: 'Absent keys, section fields, spacing bounds, and feature tags stay unchanged, null unsets' }),
) {}
class TextStyle extends Schema.Class<TextStyle, { readonly brand: unique symbol }>('TextStyle')({
    direction: Schema.OptionFromOptionalKey(Direction).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    numberingSystem: Schema.OptionFromOptionalKey(Digits.System).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    alignment: Alignment.pipe(Schema.withConstructorDefault(Effect.succeed(Alignment.cases.Justified.make({})))),
    leading: Leading.pipe(Schema.withConstructorDefault(Effect.succeed(Leading.make({})))),
    justification: Ranks.pipe(Schema.withConstructorDefault(Effect.succeed(Ranks.make({})))),
    features: Schema.Record(Tag, Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    spacing: Spacing.pipe(Schema.withConstructorDefault(Effect.succeed(Spacing.make({})))),
    marks: MarkOffsets.pipe(Schema.withConstructorDefault(Effect.succeed(MarkOffsets.make({})))),
    kashida: Kashida.pipe(Schema.withConstructorDefault(Effect.succeed(Kashida.cases.None.make({})))),
}) {
    static readonly Partial = Partial;
    static readonly merge = (style: TextStyle, change: Partial) =>
        TextStyle.makeEffect({
            ...style,
            ...Struct.evolve(change, {
                leading: (leading) => ({ ...style.leading, ...leading }),
                justification: (justification = {}) => ({
                    ...style.justification,
                    ...Struct.evolve(justification, { words: (words = {}) => Record.getSomes(Record.fromIterableWith(ScriptFamily.literals, (family) => [family, Option.fromNullishOr({ ...style.justification.words, ...words }[family])])) }),
                }),
                marks: (marks) => ({ ...style.marks, ...marks }),
                features: (features) => Record.filter({ ...style.features, ...features }, Predicate.isNotNull),
                spacing: (spacing = {}) => Record.map(style.spacing, (range, axis) => ({ ...range, ...spacing[axis] })),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    formatDigits(text: string) {
        const [end, pieces] = Array.mapAccum(text, 0, (target, character) => {
            const value = Option.match(this.numberingSystem, { onNone: () => character, onSome: (digits) => digits.format(character) });
            return [target + value.length, { value, offsets: Array.makeBy(character.length, (unit) => target + Number.clamp(value.length - 1, { minimum: 0, maximum: unit })) }] as const;
        });
        const offsets = [...pieces.flatMap(Struct.get('offsets')), end];
        return { text: pieces.map(Struct.get('value')).join(''), offset: (at: number) => offsets[at] ?? at };
    }
    resolveLineAlignment(line: { readonly last: boolean; readonly single: boolean }) {
        return Alignment.match(this.alignment, {
            Aligned: Struct.get('side'),
            Justified: ({ last, single }) => {
                const aligned = line.last ? last : 'justified';
                return aligned === 'justified' && line.single ? single : aligned;
            },
        });
    }
    computeLineHeight(size: number, extents: { readonly descent: number; readonly ascent: number }) {
        return Height.match(this.leading.height, { Auto: ({ ratio }) => size * ratio, Fixed: Struct.get('em'), Extents: ({ ratio }) => (extents.descent + extents.ascent) * ratio });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextStyle };
