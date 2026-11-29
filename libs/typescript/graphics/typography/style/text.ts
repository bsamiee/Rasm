import { Digits } from '@rasm/search/digits';
import { Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Tag } from '#/font/tables';
import { ScriptFamily } from '#/script-families/script-family';
import { Direction } from '#/style/direction';
import { Alignment, Rank, Spacing } from '#/style/justification';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AUTO_LEADING = 1.2;

// --- [MODELS] --------------------------------------------------------------------------

const FeatureValue = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const Height = Schema.TaggedUnion({
    Auto: {
        ratio: Schema.Finite.check(Schema.isGreaterThan(0))
            .annotate({ description: `Line height over the largest point size on the line, auto leading ${AUTO_LEADING}` })
            .pipe(Schema.withConstructorDefault(Effect.succeed(AUTO_LEADING))),
    },
    Fixed: { em: Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Baseline to baseline distance in em' }) },
    Extents: {
        ratio: Schema.Finite.check(Schema.isGreaterThan(0))
            .annotate({ description: 'Line height over the glyph extents depth of the line above plus the glyph extents height of the line, marks included' })
            .pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    },
}).annotate({ description: 'Line height, Auto scaling point size whatever the face metrics, Fixed holding one baseline pitch, Extents separating vocalized lines without loosening plain ones' });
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
    ...Record.map({ word: 0, alternates: 1, letter: 9, glyph: 10 }, (rank) => Rank.pipe(Schema.withConstructorDefault(Effect.succeed(rank)))),
    words: Schema.Record(ScriptFamily, Schema.optionalKey(Rank))
        .annotate({ description: 'Word space ranks by script family of the letters beside the space, over word' })
        .pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed({}))),
}).annotate({ description: 'Justification mechanism ranks, each script family mechanism ranking its own places' });
const MarkOffsets = Schema.Struct(Struct.Record(['x', 'y'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({ description: 'Mark offset in em from GDEF mark glyph placement, x right and y away from the base, below-base marks moving down' });
class TextStyle extends Schema.Class<TextStyle, { readonly brand: unique symbol }>('TextStyle')(
    {
        direction: Schema.OptionFromOptionalKey(Direction.annotate({ description: 'Paragraph direction, the bidi base level, each paragraph taking its first strong character when unset' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        numberingSystem: Schema.OptionFromOptionalKey(Digits.System.annotate({ description: 'Digits shaped text takes, source digits when unset' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
        alignment: Alignment.pipe(Schema.withConstructorDefault(Effect.sync(() => Alignment.cases.Justified.make({})))),
        leading: Leading.pipe(Schema.withConstructorDefault(Effect.sync(() => Leading.make({})))),
        justification: Ranks.pipe(Schema.withConstructorDefault(Effect.sync(() => Ranks.make({})))),
        features: Schema.Record(Tag, FeatureValue)
            .annotate({ description: 'OpenType feature values by tag, 0 disabling a default feature, above 1 selecting that alternate' })
            .pipe(Schema.withConstructorDefault(Effect.succeed({}))),
        spacing: Spacing.pipe(Schema.withConstructorDefault(Effect.sync(() => Spacing.make({})))),
        marks: MarkOffsets.pipe(Schema.withConstructorDefault(Effect.sync(() => MarkOffsets.make({})))),
        ...ScriptFamily.fields,
    },
    { description: 'Typesetting of one paragraph or run' },
) {
    static readonly Partial = TextStyle.mapFields((fields) =>
        Struct.map(Schema.optionalKey)({
            ...fields,
            direction: Schema.OptionFromNullOr(Direction),
            numberingSystem: Schema.OptionFromNullOr(Digits.System),
            ...Record.map({ leading: Leading, justification: Ranks, marks: MarkOffsets }, (section) => Schema.Struct(Struct.map(section.fields, Schema.optionalKey))),
            features: Schema.Record(Tag, Schema.NullOr(FeatureValue)),
            spacing: Schema.Struct(Record.map(Spacing.fields, (range) => Schema.optionalKey(Schema.Struct(Struct.map(range.schema.fields, Schema.optionalKey))))),
            ...ScriptFamily.partial,
        }),
    ).annotate({ description: 'Absent keys, section fields, spacing bounds and feature tags stay unchanged, null unsets direction, numbering system or a feature tag' });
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
