import { Digits } from '@rasm/search/digits';
import { Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Tag } from '#/font/tables';
import { ScriptFamily } from '#/script-families/script-family';
import { Direction } from '#/style/direction';
import { JustificationRank } from '#/style/justification-rank';

// --- [MODELS] --------------------------------------------------------------------------

const LineAlignment = Schema.Literals(['start', 'center', 'end', 'justified']);
const Alignment = Schema.TaggedUnion({
    Aligned: { side: LineAlignment.pick(['start', 'center', 'end']) },
    Justified: {
        last: LineAlignment.annotate({ description: 'Last line alignment, justified filling the measure' }).pipe(Schema.withConstructorDefault(Effect.succeed('start'))),
        single: LineAlignment.annotate({ description: 'Alignment of a justified line holding one word' }).pipe(Schema.withConstructorDefault(Effect.succeed('justified'))),
    },
});
const Spacing = Schema.Struct(
    Record.map({ word: 1, letter: 0, glyph: 1 }, (value) => {
        const range = Schema.Struct(Struct.Record(['min', 'desired', 'max'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(value))))).check(Schema.makeFilter(({ min, desired, max }) => min <= desired && desired <= max, { expected: 'min <= desired <= max' }));
        return range.pipe(Schema.withConstructorDefault(Effect.sync(() => range.make({}))));
    }),
);
const FeatureValue = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const Height = Schema.TaggedUnion({
    Auto: {
        ratio: Schema.Finite.check(Schema.isGreaterThan(0))
            .annotate({ description: 'Line height over the largest point size on the line' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(1.2))),
    },
    Fixed: { em: Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Baseline to baseline distance in em' }) },
    Extents: {
        ratio: Schema.Finite.check(Schema.isGreaterThan(0))
            .annotate({ description: 'Line height over the glyph extents depth of the line above plus the glyph extents height of the line, marks included' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    },
});
const Leading = Schema.Struct({
    height: Height.pipe(Schema.withConstructorDefault(Effect.sync(() => Height.cases.Auto.make({})))),
    ...Struct.Record(
        ['before', 'after'],
        Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0))
            .annotate({ description: 'Paragraph space in em, dropped at a column edge' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    ),
});
const Ranks = Schema.Struct({
    ...Record.map({ word: 0, alternates: 1, letter: 9, glyph: 10 }, (rank) => JustificationRank.pipe(Schema.withConstructorDefault(Effect.succeed(rank)))),
    words: Schema.Record(ScriptFamily, Schema.optionalKey(JustificationRank))
        .annotate({ description: 'Word space ranks by script family of the run, over word' })
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
});
const MarkOffsets = Schema.Struct({
    x: Schema.Finite.annotate({ description: 'Em right of GDEF mark placement' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    y: Schema.Finite.annotate({ description: 'Em away from the base, down for marks below it' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
});
class TextStyle extends Schema.Class<TextStyle, { readonly brand: unique symbol }>('TextStyle')({
    direction: Schema.OptionFromOptionalKey(Direction).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    numberingSystem: Schema.OptionFromOptionalKey(Digits.System).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    alignment: Alignment.pipe(Schema.withConstructorDefault(Effect.sync(() => Alignment.cases.Justified.make({})))),
    leading: Leading.pipe(Schema.withConstructorDefault(Effect.sync(() => Leading.make({})))),
    justification: Ranks.pipe(Schema.withConstructorDefault(Effect.sync(() => Ranks.make({})))),
    features: Schema.Record(Tag, FeatureValue).pipe(Schema.withConstructorDefault(Effect.succeed({}))),
    spacing: Spacing.pipe(Schema.withConstructorDefault(Effect.sync(() => Spacing.make({})))),
    marks: MarkOffsets.pipe(Schema.withConstructorDefault(Effect.sync(() => MarkOffsets.make({})))),
    ...ScriptFamily.fields,
}) {
    static readonly Partial = TextStyle.mapFields((fields) =>
        Struct.map(Schema.optionalKey)({
            ...fields,
            direction: Schema.OptionFromNullOr(Direction.annotate({ description: 'Bidi base level, first strong character of each paragraph when null' })),
            numberingSystem: Schema.OptionFromNullOr(Digits.System),
            ...Record.map({ leading: Leading, justification: Ranks, marks: MarkOffsets }, (section) => Schema.Struct(Struct.map(section.fields, Schema.optionalKey))),
            features: Schema.Record(Tag, Schema.NullOr(FeatureValue)),
            spacing: Schema.Struct(Record.map(Spacing.fields, (range) => Schema.optionalKey(Schema.Struct(Struct.map(range.schema.fields, Schema.optionalKey))))).annotate({ description: 'Word and letter ratios of space advance, letter added between letters, glyph ratio of glyph width' }),
            ...ScriptFamily.partial,
        }),
    ).annotate({ description: 'Absent keys, section fields, spacing bounds, and feature tags stay unchanged, null unsets' });
    static readonly merge = (settings: TextStyle, change: typeof TextStyle.Partial.Type) =>
        TextStyle.makeEffect({
            ...settings,
            ...Struct.evolve(change, {
                leading: (leading) => ({ ...settings.leading, ...leading }),
                justification: (justification) => ({ ...settings.justification, ...justification }),
                marks: (marks) => ({ ...settings.marks, ...marks }),
                features: (features) => Record.filter({ ...settings.features, ...features }, Predicate.isNotNull),
                spacing: (spacing = {}) => Record.map(settings.spacing, (range, axis) => ({ ...range, ...spacing[axis] })),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    digits(text: string) {
        return Option.match(this.numberingSystem, { onNone: () => text, onSome: (digits) => digits.format(text) });
    }
    lineAlignment(line: { readonly last: boolean; readonly single: boolean }) {
        return Alignment.match(this.alignment, {
            Aligned: Struct.get('side'),
            Justified: ({ last, single }) => {
                const aligned = line.last ? last : 'justified';
                return aligned === 'justified' && line.single ? single : aligned;
            },
        });
    }
    lineHeight(size: number, extents: { readonly descent: number; readonly ascent: number }) {
        return Height.match(this.leading.height, { Auto: ({ ratio }) => size * ratio, Fixed: Struct.get('em'), Extents: ({ ratio }) => (extents.descent + extents.ascent) * ratio });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextStyle };
