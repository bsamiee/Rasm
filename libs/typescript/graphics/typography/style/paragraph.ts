import { Array, Effect, Number, Option, Record, Schema, Struct } from 'effect';
import { defaultBreakOptions, defaultBuildOptions } from 'justif/core';
import { Tag } from '#/font/tag';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEX = { ...defaultBuildOptions, ...defaultBreakOptions };

// --- [MODELS] --------------------------------------------------------------------------

const initial =
    <S extends Schema.Top & Schema.WithoutConstructorDefault>(value: Effect.Effect<S['Type']>) =>
    (schema: S) =>
        schema.pipe(Schema.withDecodingDefaultTypeKey<S>(value), Schema.withConstructorDefault<Schema.withDecodingDefaultTypeKey<S>>(value));
const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const Rank = Schema.Natural.annotate({ description: 'Lower ranks take slack first, equal ranks share it by capacity' });
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Fraction = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const LineAlignment = Schema.Literals(['start', 'center', 'end', 'left', 'right', 'justified']).annotate({ description: 'CSS text-align side, left and right physical' });
const Alignment = Schema.TaggedUnion({
    Aligned: { side: LineAlignment.pick(['start', 'center', 'end', 'left', 'right']) },
    Justified: {
        last: LineAlignment.annotate({ description: 'CSS text-align-last, justified fills the measure' }).pipe(initial(Effect.succeed('start'))),
        single: LineAlignment.annotate({ description: 'InDesign single word justification of a justified line holding one word' }).pipe(initial(Effect.succeed('justified'))),
    },
});
const Spacing = Schema.Struct(
    Record.map({ word: { min: 0.8, desired: 1, max: 1.33 }, letter: { min: 0, desired: 0, max: 0 }, glyph: { min: 1, desired: 1, max: 1 } }, (range) =>
        Schema.Struct(Record.map(range, (value) => Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(value)))))
            .check(Schema.makeFilter(({ min, desired, max }) => Number.between(desired, { minimum: min, maximum: max }), { expected: 'min <= desired <= max' }))
            .pipe(Schema.withConstructorDefault(Effect.succeed(range))),
    ),
)
    .check(Schema.makeFilter(({ glyph }) => glyph.min > 0, { expected: 'glyph.min > 0' }))
    .annotate({ description: 'InDesign justification: word and letter ratios of the space advance, letter added between letters, glyph ratio of glyph width, min and max bounding justified paragraphs alone' });
const Priority = Schema.Struct(Record.map({ word: 0, alternates: 1, ligatures: 2, letter: 9, glyph: 10 }, (rank) => Rank.pipe(Schema.withConstructorDefault(Effect.succeed(rank)))));
const Groups = Schema.Struct({
    groups: Schema.Array(Schema.String.annotate({ description: 'ICU joining group or its Unicode alias (Beh, Farsi_Yeh), decoded where kashida reads it' })),
    except: Schema.Boolean.annotate({ description: 'Every joining group outside listed groups' }).pipe(initial(Effect.succeed(false))),
});
const among = (...groups: readonly string[]) => Option.some(Groups.make({ groups }));
const Next = Schema.TaggedUnion({ End: {}, Letter: { groups: Schema.OptionFromOptionalKey(Groups).pipe(Schema.withConstructorDefault(Effect.succeedNone)) } }).annotate({
    description: 'Letter following the pair in its join, End when the pair closes the join',
});
const Place = Schema.Struct({
    rank: Rank,
    stage: Schema.Literals(['text', 'line'])
        .annotate({ description: 'text elongates before line breaking, line fits slack after line breaking' })
        .pipe(initial(Effect.succeed('line'))),
    script: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'ISO 15924 code of the run script the place holds in (Syrc), every script when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    ...Struct.Record(['before', 'after'], Schema.OptionFromOptionalKey(Groups.annotate({ description: 'Letter beside the place, any when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone))),
    next: Schema.OptionFromOptionalKey(Next).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    half: Schema.OptionFromOptionalKey(Schema.Literals(['start', 'end']).annotate({ description: 'Half of the word holding the pair by letter count, the pair nearest that word edge first; any pair, the one nearest the word end first, when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
});
const Elongated = {
    lower: Count.annotate({ description: 'Fewest extender advances per place, target at text stage' }),
    upper: Count.annotate({ description: 'Most extender advances per place' }),
    fractional: Schema.Boolean.annotate({ description: 'Extenders narrow to the exact length, whole extender advances when false' }).pipe(initial(Effect.succeed(false))),
    places: Schema.Array(Place)
        .annotate({ description: 'Each word elongates at its lowest-rank matching letter pair: Uniscribe naskh priorities, then Syriac pairs from the word end to its midpoint, then from its start, when absent' })
        .pipe(
            initial(
                Effect.sync(() => {
                    const notYeh = Option.some(Groups.make({ groups: ['Yeh', 'FarsiYeh'], except: true }));
                    const end = Option.some(Next.cases.End.make({}));
                    const syriac = Option.some('Syrc');
                    return [
                        { rank: 2, after: among('NoJoiningGroup') },
                        { rank: 3, before: among('Seen') },
                        { rank: 3, before: among('Sad'), after: notYeh },
                        { rank: 3, before: among('Sad'), next: Option.some(Next.cases.Letter.make({})) },
                        { rank: 4, after: among('TehMarbuta', 'Heh', 'Dal'), next: end },
                        { rank: 5, after: among('Alef', 'Tah', 'Lam', 'Kaf', 'Gaf'), next: end },
                        { rank: 6, after: among('Beh'), next: Option.some(Next.cases.Letter.make({ groups: among('Reh', 'Yeh', 'FarsiYeh') })) },
                        { rank: 6, script: syriac, half: Option.some('end' as const) },
                        { rank: 7, after: among('Waw', 'Ain', 'Qaf', 'Feh'), next: end },
                        { rank: 7, script: syriac, half: Option.some('start' as const) },
                        { rank: 8, after: notYeh, next: end },
                    ].map((row) => Place.make(row));
                }),
            ),
        ),
    limit: Schema.OptionFromOptionalKey(Count.annotate({ description: 'Most places per run at text stage, per run and rank at line stage, every fitting place when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    words: Schema.OptionFromOptionalKey(Rank.annotate({ description: 'Word space rank inside cursive runs, priority.word when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
};
const Kashida = Schema.TaggedUnion({ None: {}, Tatweel: Elongated, Stretched: Elongated })
    .annotate({ description: 'Tatweel elongates cursive runs by extender characters, Stretched by jalt alternates, then extenders' })
    .check(Schema.makeFilter((kashida) => kashida._tag === 'None' || kashida.lower <= kashida.upper, { expected: 'lower <= upper' }))
    .pipe((schema) => Object.assign(schema, { elongated: schema.isAnyOf(['Tatweel', 'Stretched']) }));
const Space = Schema.Struct(Struct.Record(['before', 'after'], NonNegative.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({ description: 'Paragraph space in output units, dropped at a column edge' });
const Indent = Schema.Struct(Struct.Record(['first', 'start', 'end'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({
    description: 'Output units from the inline start and end, first added to the first line',
});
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
            .pipe(initial(Effect.succeed('none'))),
    },
}).annotate({ description: 'Optical protrudes glyphs at line edges by their optical bounds' });
const Breaking = Schema.TaggedUnion({
    FirstFit: {},
    TotalFit: {
        ...Record.map(
            {
                tolerance: NonNegative.annotate({ description: 'Badness ceiling of the hyphenating pass, TeX tolerance' }),
                pretolerance: Schema.Finite.annotate({ description: 'Badness ceiling of the pass without hyphenation, negative skips it' }),
                linePenalty: Schema.Finite.annotate({ description: 'Demerits added per line' }),
                adjDemerits: Schema.Finite.annotate({ description: 'Demerits between adjacent lines of incompatible fitness' }),
                doubleHyphenDemerits: Schema.Finite.annotate({ description: 'Demerits of consecutive hyphenated lines' }),
                finalHyphenDemerits: Schema.Finite.annotate({ description: 'Demerits of a hyphenated next-to-last line' }),
                hyphenPenalty: Schema.Finite.annotate({ description: 'Penalty of a break at a discretionary hyphen' }),
                exHyphenPenalty: Schema.Finite.annotate({ description: 'Penalty of a break after an explicit hyphen' }),
                lastLineFit: Fraction.annotate({ description: 'Share of the paragraph mean adjustment the last line takes, 0 sets it at natural width' }),
                lastLineMinWidth: Fraction.annotate({ description: 'Shortest last line in measures, 1 sets the paragraph as a rectangle' }),
            },
            (schema, parameter) => schema.pipe(initial(Effect.succeed(TEX[parameter]))),
        ),
        emergencyStretch: Schema.Union([NonNegative, Schema.Literal('auto')])
            .annotate({ description: 'Output units of stretch the final pass adds per line, auto twelve dominant space advances' })
            .pipe(initial(Effect.succeed(TEX.emergencyStretch))),
    },
}).annotate({ description: 'FirstFit sets each line in turn, TotalFit chooses breaks over the paragraph by TeX demerits' });
const Hyphens = Schema.Literals(['none', 'manual', 'auto']).annotate({ description: 'CSS hyphens: manual breaks at soft hyphens alone, auto adds language patterns' });
const HyphenateLimitChars = Schema.Struct(Struct.Record(['word', 'before', 'after'], Schema.OptionFromOptionalKey(Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeedNone)))).annotate({
    description: 'CSS hyphenate-limit-chars: fewest characters in a hyphenated word, before its hyphen, and after it, marks and inner punctuation uncounted, composer chosen when absent',
});
const WhiteSpace = Schema.Struct({
    collapse: Schema.Literals(['collapse', 'discard', 'preserve', 'preserve-breaks', 'preserve-spaces', 'break-spaces'])
        .annotate({ description: 'CSS white-space-collapse' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('collapse'))),
    wrap: Schema.Literals(['wrap', 'nowrap'])
        .annotate({ description: 'CSS text-wrap-mode' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('wrap'))),
});
const TabSize = Schema.TaggedUnion({
    Spaces: { count: NonNegative.annotate({ description: 'Space advances' }).pipe(initial(Effect.succeed(8))) },
    Length: { length: NonNegative.annotate({ description: 'Output units' }) },
}).annotate({ description: 'CSS tab-size, interval of the default stops past the last set stop' });
const TabAlignment = Schema.TaggedUnion({
    Start: {},
    Center: {},
    End: {},
    Character: { character: Schema.String.check(Schema.makeFilter((text: string) => Span.graphemes(text).length === 1, { expected: 'one grapheme cluster' })) },
}).annotate({ description: 'Character aligns its first occurrence after the tab on the stop, as a decimal tab' });
const Stop = Schema.Struct({
    position: NonNegative.annotate({ description: 'Output units from the inline start' }),
    alignment: TabAlignment.pipe(initial(Effect.succeed(TabAlignment.cases.Start.make({})))),
    leader: Schema.OptionFromOptionalKey(Schema.NonEmptyString.annotate({ description: 'Text repeated across the tab space' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
});
const Tabs = Schema.Struct({
    size: TabSize.pipe(Schema.withConstructorDefault(Effect.succeed(TabSize.cases.Spaces.make({})))),
    stops: Schema.Array(Stop)
        .check(Schema.makeFilter((stops) => Array.window(stops, 2).every(([before, after]) => before.position < after.position), { expected: 'stop positions ascending' }))
        .pipe(Schema.withConstructorDefault(Effect.succeed([]))),
}).annotate({ description: 'InDesign tab stops, then default stops' });
const InitialLetter = Schema.Struct({
    size: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)).annotate({ description: 'Lines the initial letter spans' }),
    sink: Schema.OptionFromOptionalKey(Count.annotate({ description: 'Lines the initial letter sinks, 1 raises it, size floored when absent' })).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
}).annotate({ description: 'CSS initial-letter' });
const KeptLines = Schema.TaggedUnion({
    Free: {},
    Together: {},
    Ends: Struct.Record(['start', 'end'], Count.pipe(initial(Effect.succeed(2)))),
}).annotate({ description: 'Ends keeps the first start lines (orphans) and the last end lines (widows) of a paragraph together at a frame break' });
const Keep = Schema.Struct({
    next: Schema.Natural.annotate({ description: 'Lines of the next paragraph kept in the frame of the last line' }).pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    lines: KeptLines.pipe(Schema.withConstructorDefault(Effect.succeed(KeptLines.cases.Ends.make({})))),
    start: Schema.Literals(['anywhere', 'column', 'frame'])
        .annotate({ description: 'Break the paragraph starts after' })
        .pipe(Schema.withConstructorDefault(Effect.succeed('anywhere'))),
}).annotate({ description: 'InDesign keep options' });
const Grid = Schema.Literals(['none', 'all', 'first']).annotate({ description: 'Lines aligned to the baseline grid' });
const WritingMode = Schema.Literals(['horizontal-tb', 'vertical-rl', 'vertical-lr', 'sideways-rl', 'sideways-lr']).annotate({ description: 'CSS writing-mode' });
const Ligatures = Schema.Array(Tag).check(Schema.isUnique()).annotate({ description: 'GSUB ligature features justification turns on or off at priority.ligatures' });

class Partial extends Schema.Opaque<Partial>()(
    Schema.Struct({
        direction: Schema.OptionFromNullOr(Direction.annotate({ description: 'Bidi paragraph level, first strong character when null' })),
        writingMode: WritingMode,
        alignment: Alignment,
        spacing: Schema.Struct(Record.map(Spacing.fields, (range) => Schema.optionalKey(range.schema.mapFields(Struct.map(Schema.optionalKey))))),
        priority: Priority.mapFields(Struct.map(Schema.optionalKey)),
        ligatures: Ligatures,
        kashida: Kashida,
        space: Space.mapFields(Struct.map(Schema.optionalKey)),
        indent: Indent.mapFields(Struct.map(Schema.optionalKey)),
        initialLetter: Schema.OptionFromNullOr(InitialLetter),
        tabs: Tabs.mapFields(Struct.map(Schema.optionalKey)),
        whiteSpace: WhiteSpace.mapFields(Struct.map(Schema.optionalKey)),
        breaking: Breaking,
        lineBreak: LineBreak.mapFields(Struct.map(Schema.optionalKey)),
        hyphens: Hyphens,
        hyphenateLimitChars: Schema.Struct(Record.map(HyphenateLimitChars.fields, () => Schema.Natural.pipe(Schema.OptionFromNullOr, Schema.optionalKey))),
        margins: Margins,
        keep: Keep.mapFields(Struct.map(Schema.optionalKey)),
        grid: Grid,
    })
        .mapFields(Struct.map(Schema.optionalKey))
        .annotate({ description: 'Absent keys and section fields stay unchanged, null unsets' }),
) {}
class ParagraphStyle extends Schema.Class<ParagraphStyle, { readonly brand: unique symbol }>('ParagraphStyle')({
    direction: Schema.OptionFromOptionalKey(Direction).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    writingMode: WritingMode.pipe(Schema.withConstructorDefault(Effect.succeed('horizontal-tb'))),
    alignment: Alignment.pipe(Schema.withConstructorDefault(Effect.succeed(Alignment.cases.Aligned.make({ side: 'start' })))),
    spacing: Spacing.pipe(Schema.withConstructorDefault(Effect.succeed(Spacing.make({})))),
    priority: Priority.pipe(Schema.withConstructorDefault(Effect.succeed(Priority.make({})))),
    ligatures: Ligatures.pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    kashida: Kashida.pipe(Schema.withConstructorDefault(Effect.succeed(Kashida.cases.None.make({})))),
    space: Space.pipe(Schema.withConstructorDefault(Effect.succeed(Space.make({})))),
    indent: Indent.pipe(Schema.withConstructorDefault(Effect.succeed(Indent.make({})))),
    initialLetter: Schema.OptionFromOptionalKey(InitialLetter).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
    tabs: Tabs.pipe(Schema.withConstructorDefault(Effect.succeed(Tabs.make({})))),
    whiteSpace: WhiteSpace.pipe(Schema.withConstructorDefault(Effect.succeed(WhiteSpace.make({})))),
    breaking: Breaking.pipe(Schema.withConstructorDefault(Effect.succeed(Breaking.cases.TotalFit.make({})))),
    lineBreak: LineBreak.pipe(Schema.withConstructorDefault(Effect.succeed(LineBreak.make({})))),
    hyphens: Hyphens.pipe(Schema.withConstructorDefault(Effect.succeed('manual'))),
    hyphenateLimitChars: HyphenateLimitChars.pipe(Schema.withConstructorDefault(Effect.succeed(HyphenateLimitChars.make({})))),
    margins: Margins.pipe(Schema.withConstructorDefault(Effect.succeed(Margins.cases.Flush.make({})))),
    keep: Keep.pipe(Schema.withConstructorDefault(Effect.succeed(Keep.make({})))),
    grid: Grid.pipe(Schema.withConstructorDefault(Effect.succeed('none'))),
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
                tabs: (tabs) => ({ ...style.tabs, ...tabs }),
                whiteSpace: (whiteSpace) => ({ ...style.whiteSpace, ...whiteSpace }),
                lineBreak: (lineBreak) => ({ ...style.lineBreak, ...lineBreak }),
                hyphenateLimitChars: (limits) => ({ ...style.hyphenateLimitChars, ...limits }),
                keep: (keep) => ({ ...style.keep, ...keep }),
            }),
        }).pipe(Effect.mapError((issue) => new Schema.SchemaError(issue)));

    used() {
        return Alignment.match(this.alignment, {
            Aligned: () => ParagraphStyle.make({ ...this, spacing: Record.map(this.spacing, ({ desired }) => ({ min: desired, desired, max: desired })), ligatures: [] }),
            Justified: () => this,
        });
    }
    lineAlignment(line: { readonly last: boolean; readonly single: boolean; readonly direction: Direction }) {
        const [left, right] = Direction.toVisual(line.direction, 'start' as const, 'end' as const);
        const sides = { start: 'start', center: 'center', end: 'end', left, right, justified: 'justified' } as const;
        return sides[
            Alignment.match(this.alignment, {
                Aligned: Struct.get('side'),
                Justified: ({ last, single }) => {
                    const aligned = line.last ? last : 'justified';
                    return aligned === 'justified' && line.single ? single : aligned;
                },
            })
        ];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ParagraphStyle };
