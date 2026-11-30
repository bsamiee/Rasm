import { Array, Function, Option, Record, Result, Schema, Struct } from 'effect';
import { distribute, finish, lineWidth, MECHANISMS, type Measured, prepared, ranks, SPACINGS, type Styled } from '#/composition/justification';
import { ScriptFamily } from '#/script-families/script-family';
import { Levels } from '#/shaping/bidi';
import { Span, words } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';
import { Direction } from '#/style/direction';

// --- [MODELS] --------------------------------------------------------------------------

class Line extends Schema.Class<Line, { readonly brand: unique symbol }>('Line')({
    runs: Schema.NonEmptyArray(
        Schema.Struct({
            shaped: ShapedText,
            ratios: Schema.Struct(Struct.Record(SPACINGS, Schema.Finite)).annotate({ description: 'Applied spacing ratios' }),
            level: Schema.Int.annotate({ description: 'Bidi embedding level, odd setting right to left' }),
        }),
    ).annotate({ description: 'Style runs cut at bidi level boundaries in logical order, set from offset in the visual order their levels give' }),
    direction: Direction.annotate({ description: 'Paragraph direction, the bidi base level' }),
    offset: Schema.Finite.annotate({ description: 'Em from the line left edge to its first glyph, slack placed by alignment and direction' }),
    slack: Schema.Finite.annotate({ description: 'Width left in em, negative when overfull' }),
    addedWidths: Schema.Record(Schema.String, Schema.Finite).annotate({ description: 'Width each mechanism added in em, keyed by spacing axis, alternates, or script family mechanism' }),
}) {
    static readonly natural = (runs: Array.NonEmptyReadonlyArray<Styled>) => lineWidth(Array.map(itemized(runs).items, ({ item }) => prepared(item)));
    static readonly of = (runs: Array.NonEmptyReadonlyArray<Styled>, width: number, last = false): Line => {
        const { text, direction, items } = itemized(runs);
        const alignment = Array.headNonEmpty(runs).settings.lineAlignment({ last, single: words(text).length <= 1 });
        const aligned = { start: 0, center: 0.5, end: 1, justified: 0 }[alignment];
        const unjustified = Array.map(items, ({ item }) => prepared(item));
        const justifying = alignment === 'justified' || width < lineWidth(unjustified);
        const distributed = justifying ? ranks(unjustified).reduce<Array.NonEmptyReadonlyArray<Measured>>((line, rank) => distribute(line, rank, width), unjustified) : unjustified;
        const finished = Array.map(distributed, finish);
        const slack = width - Math.sumPrecise(finished.map(({ shaped }) => shaped.advance));
        return Line.make({
            runs: Array.zipWith(finished, items, ({ shaped, ratios }, { level }) => ({ shaped, ratios, level })),
            direction,
            offset: slack * Direction.fromLeft(direction, aligned),
            slack,
            addedWidths: Record.map(Struct.Record(MECHANISMS, 0), (_, mechanism) => Math.sumPrecise(finished.map(({ added }) => added[mechanism] ?? 0))),
        });
    };

    get advance() {
        return Math.sumPrecise(this.runs.map(({ shaped }) => shaped.advance));
    }
    get extents() {
        const visual = Levels.order(this.runs.map(Struct.get('level'))).map((index) => Array.getUnsafe(this.runs, index));
        const [, boxes] = Array.mapAccum(visual, this.offset, (left, { shaped }) => [left + shaped.advance, Option.map(shaped.extents, (box) => ({ ...box, minX: box.minX + left, maxX: box.maxX + left }))] as const);
        return ShapedText.enclosing(Array.getSomes(boxes));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const itemized = (runs: Array.NonEmptyReadonlyArray<Styled>) => {
    const [, placed] = Array.mapAccum(runs, 0, (at, styled) => {
        const span = Option.getOrElse(styled.run.item, () => Span.make({ start: 0, end: styled.run.text.length }));
        return [at + span.length, { ...styled, span, line: Span.make({ start: at, end: at + span.length }) }] as const;
    });
    const text = placed.map(({ run, span }) => span.slice(run.text)).join('');
    const kerns = placed.flatMap(({ run, span, line }) => run.kerns.filter(({ index }) => span.contains(index)).map((row) => ({ ...row, index: row.index - span.start + line.start })));
    const direction = Option.getOrElse(Array.headNonEmpty(runs).settings.direction, () => Levels.base(text));
    const overrides = Array.filterMap(placed, ({ run, line }) => Option.match(run.direction, { onNone: () => Result.failVoid, onSome: (overriding) => Result.succeed({ span: line, direction: overriding }) }));
    const levels = Levels.line(text, Levels.of(text, Option.some(direction), overrides), direction);
    const items = Array.flatMap(placed, ({ face, run, settings, span, line }) =>
        Array.map(Array.match(Levels.runs(levels, line), { onEmpty: () => Array.of({ span: line, level: Levels.paragraph(direction) }), onNonEmpty: Function.identity }), ({ span: cut, level }) => {
            const item = Span.make({ start: span.start + cut.start - line.start, end: span.start + cut.end - line.start });
            const touching = kerns.filter(({ index, length }) => index - 1 < cut.end && cut.start < index + length).map((row) => ({ ...row, index: row.index - line.start + span.start }));
            return { level, item: { face, settings, run: { ...run, item: Option.some(item), direction: Option.some(Levels.direction(level)), kerns: touching }, scriptFamily: ScriptFamily.of(item.slice(run.text)) } };
        }),
    );
    return { text, direction, items };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
