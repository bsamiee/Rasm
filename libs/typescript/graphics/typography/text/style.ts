import { Digits } from '@rasm/format/digits';
import { Effect, flow, Number, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Tag } from '#/font/tag';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import { Direction } from '#/text/direction';
import { ScriptFamily } from '#/text/script-family';

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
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
        kashida: ParagraphStyle.fields.kashida,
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
    kashida: ParagraphStyle.fields.kashida,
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

    character() {
        return CharacterStyle.make({ features: this.features, marks: this.marks, numberingSystem: this.numberingSystem });
    }
    paragraph() {
        const { words, ...priority } = this.justification;
        return ParagraphStyle.make({
            direction: this.direction,
            alignment: this.alignment,
            spacing: this.spacing,
            priority: ParagraphStyle.fields.priority.schema.make({ ...priority, word: words.latin ?? priority.word }),
            kashida: Option.match(Option.liftPredicate(this.kashida, ParagraphStyle.fields.kashida.schema.elongated), {
                onNone: () => this.kashida,
                onSome: (elongated) => ({ ...elongated, words: Option.orElse(Option.fromUndefinedOr(words['perso-arabic']), () => elongated.words) }),
            }),
        });
    }
    formatDigits(text: string) {
        return this.character().formatDigits(text);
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
