import { Effect, Number, Option, Record, Schema, Struct } from 'effect';
import { Direction } from '#/text/direction';

// --- [MODELS] --------------------------------------------------------------------------

const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const Rank = Schema.Natural.annotate({ description: 'Lower ranks take slack first, equal ranks share it by capacity' });
const Em = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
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
).annotate({ description: 'Word and letter ratios of the space advance, letter added between letters, glyph ratio of glyph width' });
const Priority = Schema.Struct(Record.map({ word: 0, alternates: 1, letter: 9, glyph: 10 }, (rank) => Rank.pipe(Schema.withConstructorDefault(Effect.succeed(rank)))));
const Groups = Schema.Struct({
    groups: Schema.Array(Schema.String.annotate({ description: 'ICU joining group (Beh, FarsiYeh)' })),
    except: Schema.Boolean.annotate({ description: 'Every joining group outside listed groups' }).pipe(Schema.withConstructorDefault(Effect.succeed(false))),
});
const among = (...groups: readonly string[]) => Option.some(Groups.make({ groups }));
const Next = Schema.TaggedUnion({ End: {}, Letter: { groups: Schema.OptionFromOptionalKey(Groups).pipe(Schema.withConstructorDefault(Effect.succeedNone)) } }).annotate({
    description: 'Letter following the pair in its join, End when the pair closes the join',
});
const Place = Schema.Struct({
    rank: Rank,
    stage: Schema.Literals(['text', 'line'])
        .annotate({ description: 'text elongates before line breaking, line fits slack after line breaking' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('line'))),
    ...Struct.Record(['before', 'after'], Schema.OptionFromOptionalKey(Groups.annotate({ description: 'Letter beside the place, any when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    next: Schema.OptionFromOptionalKey(Next).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
});
const Elongated = {
    lower: Count.annotate({ description: 'Minimum nuqta per place, target at text stage' }),
    upper: Count.annotate({ description: 'Maximum nuqta per place' }),
    fractional: Schema.Boolean.annotate({ description: 'Tatweels narrow to the exact length, whole tatweels when false' }).pipe(Schema.withConstructorDefault(Effect.succeed(false))),
    places: Schema.Array(Place)
        .annotate({ description: 'Each word elongates at its lowest-rank matching letter pair, Uniscribe naskh priorities when absent' })
        .pipe(
            Schema.withConstructorDefault(
                Effect.sync(() => {
                    const notYeh = Option.some(Groups.make({ groups: ['Yeh', 'FarsiYeh'], except: true }));
                    const end = Option.some(Next.cases.End.make({}));
                    return [
                        { rank: 2, after: among('NoJoiningGroup') },
                        { rank: 3, before: among('Seen') },
                        { rank: 3, before: among('Sad'), after: notYeh },
                        { rank: 3, before: among('Sad'), next: Option.some(Next.cases.Letter.make({})) },
                        { rank: 4, after: among('TehMarbuta', 'Heh', 'Dal'), next: end },
                        { rank: 5, after: among('Alef', 'Tah', 'Lam', 'Kaf', 'Gaf'), next: end },
                        { rank: 6, after: among('Beh'), next: Option.some(Next.cases.Letter.make({ groups: among('Reh', 'Yeh', 'FarsiYeh') })) },
                        { rank: 7, after: among('Waw', 'Ain', 'Qaf', 'Feh'), next: end },
                        { rank: 8, after: notYeh, next: end },
                    ].map((row) => Place.make(row));
                }),
            ),
        ),
    limit: Schema.OptionFromOptionalKey(Count.annotate({ description: 'Most places per run at text stage, per run and rank at line stage, every fitting place when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    words: Schema.OptionFromOptionalKey(Rank.annotate({ description: 'Word space rank inside cursive runs, priority.word when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
};
const Kashida = Schema.TaggedUnion({ None: {}, Tatweel: Elongated, Stretched: Elongated })
    .annotate({ description: 'Tatweel elongates cursive runs by tatweel characters, Stretched by jalt alternates, then tatweels' })
    .check(Schema.makeFilter((kashida) => kashida._tag === 'None' || kashida.lower <= kashida.upper, { expected: 'lower <= upper' }))
    .pipe((schema) => Object.assign(schema, { elongated: schema.isAnyOf(['Tatweel', 'Stretched']) }));
const Space = Schema.Struct(Struct.Record(['before', 'after'], Em.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({ description: 'Paragraph space in em, dropped at a column edge' });
const Indent = Schema.Struct(Struct.Record(['first', 'start', 'end'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({ description: 'Em from the inline start and end, first added to the first line' });
const LineBreak = Schema.Struct({
    strictness: Schema.Literals(['Loose', 'Normal', 'Strict', 'Anywhere'])
        .annotate({ description: 'CSS line-break' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('Normal'))),
    words: Schema.Literals(['Normal', 'BreakAll', 'KeepAll'])
        .annotate({ description: 'CSS word-break' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('Normal'))),
});
const Margins = Schema.TaggedUnion({
    Flush: {},
    Optical: {
        hanging: Schema.Literals(['none', 'line-end-only', 'first-line-and-line-ends', 'all-line-edges'])
            .annotate({ description: 'Line edges where marginal punctuation hangs whole' })
            .pipe(Schema.withConstructorDefault(Effect.succeed('none'))),
    },
}).annotate({ description: 'Optical protrudes glyphs at line edges by their optical bounds' });
const Breaking = Schema.Literals(['first-fit', 'total-fit', 'balanced']).annotate({ description: 'first-fit sets each line in turn, total-fit chooses breaks over the paragraph, balanced evens line lengths' });
const Hyphens = Schema.Literals(['none', 'manual', 'auto']).annotate({ description: 'CSS hyphens: manual breaks at soft hyphens alone, auto adds language patterns' });

class Partial extends Schema.Opaque<Partial>()(
    Schema.Struct({
        direction: Schema.OptionFromNullOr(Direction.annotate({ description: 'Bidi paragraph level, first strong character when null' })),
        alignment: Alignment,
        spacing: Schema.Struct(Record.map(Spacing.fields, (range) => Schema.optionalKey(range.schema.mapFields(Struct.map(Schema.optionalKey))))),
        priority: Priority.mapFields(Struct.map(Schema.optionalKey)),
        kashida: Kashida,
        space: Space.mapFields(Struct.map(Schema.optionalKey)),
        indent: Indent.mapFields(Struct.map(Schema.optionalKey)),
        breaking: Breaking,
        lineBreak: LineBreak.mapFields(Struct.map(Schema.optionalKey)),
        hyphens: Hyphens,
        margins: Margins,
    })
        .mapFields(Struct.map(Schema.optionalKey))
        .annotate({ description: 'Absent keys and section fields stay unchanged, null unsets' }),
) {}
class ParagraphStyle extends Schema.Class<ParagraphStyle, { readonly brand: unique symbol }>('ParagraphStyle')({
    direction: Schema.OptionFromOptionalKey(Direction).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    alignment: Alignment.pipe(Schema.withConstructorDefault(Effect.succeed(Alignment.cases.Aligned.make({ side: 'start' })))),
    spacing: Spacing.pipe(Schema.withConstructorDefault(Effect.succeed(Spacing.make({})))),
    priority: Priority.pipe(Schema.withConstructorDefault(Effect.succeed(Priority.make({})))),
    kashida: Kashida.pipe(Schema.withConstructorDefault(Effect.succeed(Kashida.cases.None.make({})))),
    space: Space.pipe(Schema.withConstructorDefault(Effect.succeed(Space.make({})))),
    indent: Indent.pipe(Schema.withConstructorDefault(Effect.succeed(Indent.make({})))),
    breaking: Breaking.pipe(Schema.withConstructorDefault(Effect.succeed('total-fit'))),
    lineBreak: LineBreak.pipe(Schema.withConstructorDefault(Effect.succeed(LineBreak.make({})))),
    hyphens: Hyphens.pipe(Schema.withConstructorDefault(Effect.succeed('manual'))),
    margins: Margins.pipe(Schema.withConstructorDefault(Effect.succeed(Margins.cases.Flush.make({})))),
}) {
    static readonly Partial = Partial;
    static readonly merge = (style: ParagraphStyle, change: Partial) =>
        ParagraphStyle.makeEffect({
            ...style,
            ...Struct.evolve(change, {
                spacing: (spacing = {}) => Record.map(style.spacing, (range, axis) => ({ ...range, ...spacing[axis] })),
                priority: (priority) => ({ ...style.priority, ...priority }),
                space: (space) => ({ ...style.space, ...space }),
                indent: (indent) => ({ ...style.indent, ...indent }),
                lineBreak: (lineBreak) => ({ ...style.lineBreak, ...lineBreak }),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    lineAlignment(line: { readonly last: boolean; readonly single: boolean }) {
        return Alignment.match(this.alignment, {
            Aligned: Struct.get('side'),
            Justified: ({ last, single }) => {
                const aligned = line.last ? last : 'justified';
                return aligned === 'justified' && line.single ? single : aligned;
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ParagraphStyle };
