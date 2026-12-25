import { Array, Effect, Function, Number, Option, Record, Schema, Struct } from 'effect';
import { defaultBreakOptions, defaultBuildOptions } from 'justif/core';
import { Tag } from '#/font/tag';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';
import { withDefault } from '#/with-default';

// --- [VALUES] --------------------------------------------------------------------------

const TEX = { ...defaultBuildOptions, ...defaultBreakOptions };

// --- [TYPES] ---------------------------------------------------------------------------

const Count = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Fraction = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const LineAlignment = Schema.Literals(['start', 'center', 'end', 'left', 'right', 'justified']);
const Alignment = Schema.TaggedUnion({
    Aligned: { side: LineAlignment.pick(['start', 'center', 'end', 'left', 'right']).annotate({ description: 'CSS text-align side, with physical left and right' }) },
    Justified: {
        last: LineAlignment.pipe(withDefault(Effect.succeed('start')), Schema.annotateEncoded({ description: 'CSS text-align-last, where justified fills the measure' })),
        single: LineAlignment.pipe(withDefault(Effect.succeed('justified')), Schema.annotateEncoded({ description: 'Alignment of a justified line containing one word' })),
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
    .annotate({ description: 'Word and letter ratios of the space advance, letter added between letters, and glyph ratio of glyph width. Minimum and maximum bound justified paragraphs' });
const Priority = Schema.Struct(Record.map({ word: 0, alternates: 1, ligatures: 2, letter: 9, glyph: 10 }, (rank) => Schema.Natural.pipe(Schema.withConstructorDefault(Effect.succeed(rank)))));
const Groups = Schema.Struct({
    groups: Schema.Array(Schema.String).annotate({ description: 'ICU joining group or its Unicode alias (Beh, Farsi_Yeh), decoded during kashida placement' }),
    except: Schema.Boolean.pipe(withDefault(Effect.succeed(false)), Schema.annotateEncoded({ description: 'Selects every joining group outside the listed groups' })),
});
const among = (...groups: readonly string[]) => Option.some(Groups.make({ groups }));
const FollowingLetter = Schema.TaggedUnion({ End: {}, Letter: { groups: Schema.OptionFromOptionalKey(Groups).pipe(Schema.withConstructorDefault(Effect.succeedNone)) } });
const Place = Schema.Struct({
    rank: Schema.Natural.annotate({ description: 'Lower ranks take slack first. Equal ranks share it by capacity' }),
    stage: Schema.Literals(['text', 'line']).pipe(withDefault(Effect.succeed('line')), Schema.annotateEncoded({ description: 'Text elongates before line breaking. Line fits slack after line breaking' })),
    script: Schema.OptionFromOptionalKey(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeedNone), Schema.annotateEncoded({ description: 'ISO 15924 code for the run script (Syrc). Absent means any script' })),
    ...Struct.Record(['before', 'after'], Schema.OptionFromOptionalKey(Groups).pipe(Schema.withConstructorDefault(Effect.succeedNone), Schema.annotateEncoded({ description: 'Letter beside the place. Absent means any letter' }))),
    next: Schema.OptionFromOptionalKey(FollowingLetter).pipe(Schema.withConstructorDefault(Effect.succeedNone), Schema.annotateEncoded({ description: 'Letter following the pair in its join. End means the pair closes the join' })),
    half: Schema.OptionFromOptionalKey(Schema.Literals(['start', 'end'])).pipe(Schema.withConstructorDefault(Effect.succeedNone), Schema.annotateEncoded({ description: 'Half of the word containing the pair by letter count, nearest that edge first. Absent means any pair, nearest the word end first' })),
});
const Elongated = {
    lower: Count.annotate({ description: 'Fewest extender advances per place. Target at the text stage' }),
    upper: Count.annotate({ description: 'Most extender advances per place' }),
    fractional: Schema.Boolean.pipe(withDefault(Effect.succeed(false)), Schema.annotateEncoded({ description: 'Extenders narrow to the exact length. False uses whole extender advances' })),
    places: Schema.Array(Place).pipe(
        withDefault(
            Effect.sync(() => {
                const notYeh = Option.some(Groups.make({ groups: ['Yeh', 'FarsiYeh'], except: true }));
                const end = Option.some(FollowingLetter.cases.End.make({}));
                const syriac = Option.some('Syrc');
                return [
                    { rank: 2, after: among('NoJoiningGroup') },
                    { rank: 3, before: among('Seen') },
                    { rank: 3, before: among('Sad'), after: notYeh },
                    { rank: 3, before: among('Sad'), next: Option.some(FollowingLetter.cases.Letter.make({})) },
                    { rank: 4, after: among('TehMarbuta', 'Heh', 'Dal'), next: end },
                    { rank: 5, after: among('Alef', 'Tah', 'Lam', 'Kaf', 'Gaf'), next: end },
                    { rank: 6, after: among('Beh'), next: Option.some(FollowingLetter.cases.Letter.make({ groups: among('Reh', 'Yeh', 'FarsiYeh') })) },
                    { rank: 6, script: syriac, half: Option.some('end' as const) },
                    { rank: 7, after: among('Waw', 'Ain', 'Qaf', 'Feh'), next: end },
                    { rank: 7, script: syriac, half: Option.some('start' as const) },
                    { rank: 8, after: notYeh, next: end },
                ].map((row) => Place.make(row));
            }),
        ),
        Schema.annotateEncoded({ description: 'By default each word elongates at its lowest-rank matching letter pair. Uses Uniscribe naskh priorities, then Syriac pairs from the word end to its midpoint, then from its start' }),
    ),
    limit: Schema.OptionFromOptionalKey(Count).pipe(Schema.withConstructorDefault(Effect.succeedNone), Schema.annotateEncoded({ description: 'Maximum places per run at the text stage, or per run and rank at the line stage. Absent means every fitting place' })),
    wordRank: Schema.OptionFromOptionalKey(Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeedNone), Schema.annotateEncoded({ description: 'Word space rank inside cursive runs. Defaults to priority.word' })),
};
const Kashida = Schema.TaggedUnion({ None: {}, Tatweel: Elongated, Stretched: Elongated })
    .check(Schema.makeFilter((kashida) => kashida._tag === 'None' || kashida.lower <= kashida.upper, { expected: 'lower <= upper' }))
    .annotate({ description: 'Tatweel elongates cursive runs by extender characters. Stretched uses jalt alternates, then extenders' });
const Space = Schema.Struct(Struct.Record(['before', 'after'], NonNegative.pipe(Schema.withConstructorDefault(Effect.succeed(0))))).annotate({ description: 'Paragraph space in output units, dropped at a column edge' });
const Indent = Schema.Struct(Struct.Record(['first', 'start', 'end'], Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0)))));
const LineBreak = Schema.Struct({ strictness: Schema.Literals(['Loose', 'Normal', 'Strict', 'Anywhere']).pipe(Schema.withConstructorDefault(Effect.succeed('Normal'))), words: Schema.Literals(['Normal', 'BreakAll', 'KeepAll']).pipe(Schema.withConstructorDefault(Effect.succeed('Normal'))) });
const MarginAlignment = Schema.TaggedUnion({ Flush: {}, Optical: { hangingPunctuation: Schema.Literals(['none', 'line-end-only', 'first-line-and-line-ends', 'all-line-edges']).pipe(withDefault(Effect.succeed('none'))) } });
const Breaking = Schema.TaggedUnion({
    FirstFit: {},
    TotalFit: {
        ...Record.map(
            { tolerance: NonNegative, pretolerance: Schema.Finite, linePenalty: Schema.Finite, adjDemerits: Schema.Finite, doubleHyphenDemerits: Schema.Finite, finalHyphenDemerits: Schema.Finite, hyphenPenalty: Schema.Finite, exHyphenPenalty: Schema.Finite, lastLineFit: Fraction, lastLineMinWidth: Fraction },
            (schema, parameter) => schema.pipe(withDefault(Effect.succeed(TEX[parameter]))),
        ),
        emergencyStretch: Schema.Union([NonNegative, Schema.Literal('auto')]).pipe(withDefault(Effect.succeed(TEX.emergencyStretch))),
    },
});
const Hyphens = Schema.Literals(['none', 'manual', 'auto']);
const HyphenateLimitChars = Schema.Struct(Struct.Record(['word', 'before', 'after'], Schema.OptionFromOptionalKey(Schema.Natural).pipe(Schema.withConstructorDefault(Effect.succeedNone))));
const WhiteSpace = Schema.Struct({
    collapse: Schema.Literals(['collapse', 'discard', 'preserve', 'preserve-breaks', 'preserve-spaces', 'break-spaces']).pipe(Schema.withConstructorDefault(Effect.succeed('collapse'))),
    wrap: Schema.Literals(['wrap', 'nowrap']).pipe(Schema.withConstructorDefault(Effect.succeed('wrap'))),
});
const TabSize = Schema.TaggedUnion({ Spaces: { count: NonNegative.pipe(withDefault(Effect.succeed(8))) }, Length: { length: NonNegative } });
const TabAlignment = Schema.TaggedUnion({ Start: {}, Center: {}, End: {}, Character: { character: Schema.String.check(Schema.makeFilter((text: string) => Span.graphemes(text).length === 1, { expected: 'one grapheme cluster' })) } });
const Stop = Schema.Struct({ position: NonNegative, alignment: TabAlignment.pipe(withDefault(Effect.succeed(TabAlignment.cases.Start.make({})))), leader: Schema.OptionFromOptionalKey(Schema.NonEmptyString).pipe(Schema.withConstructorDefault(Effect.succeedNone)) });
const Tabs = Schema.Struct({
    size: TabSize.pipe(Schema.withConstructorDefault(Effect.succeed(TabSize.cases.Spaces.make({})))),
    stops: Schema.Array(Stop)
        .check(Schema.makeFilter((stops) => Array.window(stops, 2).every(([before, after]) => before.position < after.position), { expected: 'stop positions ascending' }))
        .pipe(Schema.withConstructorDefault(Effect.succeed([]))),
});
const InitialLetter = Schema.Struct({ size: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)), sink: Schema.OptionFromOptionalKey(Count).pipe(Schema.withConstructorDefault(Effect.succeedNone)) });
const KeepLines = Schema.TaggedUnion({ None: {}, Together: {}, Ends: Struct.Record(['start', 'end'], Count.pipe(withDefault(Effect.succeed(2)))) });
const Keep = Schema.Struct({
    next: Schema.Natural.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    lines: KeepLines.pipe(Schema.withConstructorDefault(Effect.succeed(KeepLines.cases.Ends.make({})))),
    start: Schema.Literals(['anywhere', 'column', 'frame']).pipe(Schema.withConstructorDefault(Effect.succeed('anywhere'))),
});
const Grid = Schema.Literals(['none', 'all', 'first']);
const WritingMode = Schema.Literals(['horizontal-tb', 'vertical-rl', 'vertical-lr', 'sideways-rl', 'sideways-lr']);
const Ligatures = Schema.Array(Tag).check(Schema.isUnique());

class ParagraphStyle extends Schema.Class<ParagraphStyle, { readonly brand: unique symbol }>('ParagraphStyle')({
    direction: Schema.OptionFromOptionalKey(TextDirection).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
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
    marginAlignment: MarginAlignment.pipe(Schema.withConstructorDefault(Effect.succeed(MarginAlignment.cases.Flush.make({})))),
    keep: Keep.pipe(Schema.withConstructorDefault(Effect.succeed(Keep.make({})))),
    grid: Grid.pipe(Schema.withConstructorDefault(Effect.succeed('none'))),
}) {
    static readonly Alignment = Alignment;
    static readonly Breaking = Breaking;
    static readonly Kashida = Kashida;
    static readonly Keep = Keep;
    static readonly MarginAlignment = MarginAlignment;
    static readonly Space = Space;
    static readonly Partial = Schema.Struct({
        direction: Schema.OptionFromNullOr(TextDirection),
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
        marginAlignment: MarginAlignment,
        keep: Keep.mapFields(Struct.map(Schema.optionalKey)),
        grid: Grid,
    }).mapFields(Struct.map(Schema.optionalKey));
    static readonly of = (settings?: ParagraphStyle | (typeof ParagraphStyle.Partial)['Encoded']): ParagraphStyle => {
        const given = settings === undefined || isStyle(settings) ? settings : ParagraphStyle.make(PLAIN().#overlay(decodePartial(settings)));
        return given ?? PLAIN();
    };

    static readonly decode = (settings?: Parameters<typeof ParagraphStyle.of>[0], base: ParagraphStyle = ParagraphStyle.of()): Effect.Effect<ParagraphStyle, Schema.SchemaError> =>
        settings === undefined || isStyle(settings) ? Effect.succeed(settings ?? base) : Effect.flatMap(Schema.decodeEffect(ParagraphStyle.Partial)(settings), (change) => base.merge(change));

    merge(change: (typeof ParagraphStyle.Partial)['Type']) {
        return Effect.mapError(ParagraphStyle.makeEffect(this.#overlay(change)), (issue) => new Schema.SchemaError(issue));
    }
    #overlay(change: (typeof ParagraphStyle.Partial)['Type']) {
        return {
            ...this,
            ...Struct.evolve(change, {
                spacing: (spacing = {}) => Record.map(this.spacing, (range, axis) => ({ ...range, ...spacing[axis] })),
                priority: (priority) => ({ ...this.priority, ...priority }),
                space: (space) => ({ ...this.space, ...space }),
                indent: (indent) => ({ ...this.indent, ...indent }),
                tabs: (tabs) => ({ ...this.tabs, ...tabs }),
                whiteSpace: (whiteSpace) => ({ ...this.whiteSpace, ...whiteSpace }),
                lineBreak: (lineBreak) => ({ ...this.lineBreak, ...lineBreak }),
                hyphenateLimitChars: (limits) => ({ ...this.hyphenateLimitChars, ...limits }),
                keep: (keep) => ({ ...this.keep, ...keep }),
            }),
        };
    }
    used() {
        return Alignment.match(this.alignment, { Aligned: () => ParagraphStyle.make({ ...this, spacing: Record.map(this.spacing, ({ desired }) => ({ min: desired, desired, max: desired })), ligatures: [] }), Justified: () => this });
    }
    lineAlignment(line: { readonly last: boolean; readonly single: boolean; readonly direction: TextDirection }) {
        const [left, right] = TextDirection.toVisual(line.direction, 'start' as const, 'end' as const);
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const isStyle = Schema.is(ParagraphStyle);
const decodePartial = Schema.decodeSync(ParagraphStyle.Partial);
const PLAIN = Function.constant(ParagraphStyle.make({}));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ParagraphStyle };
