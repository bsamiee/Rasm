import { Array, Function, Option, Result, Schema, Struct } from 'effect';
import { Justification } from '#/composition/justification';
import type { Face } from '#/font/face';
import { ScriptFamily } from '#/script-families/script-family';
import { Bidi } from '#/shaping/bidi';
import { ShapedText } from '#/shaping/shaped-text';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';

// --- [TYPES] ---------------------------------------------------------------------------

interface Styled {
    readonly face: Face;
    readonly run: typeof ShapedText.Run.Type;
    readonly settings: TextStyle;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALIGNMENT_OFFSET = { start: 0, center: 0.5, end: 1, justified: 0 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Line extends Schema.Class<Line, { readonly brand: unique symbol }>('Line')({
    runs: Schema.NonEmptyArray(Schema.Struct({ shaped: ShapedText, ratios: Schema.Struct(Struct.Record(Struct.keys(TextStyle.fields.spacing.schema.fields), Schema.Finite)), level: Schema.Int })).annotate({ description: 'Shaped runs in logical order with bidi embedding levels' }),
    direction: Direction,
    ...Struct.Record(['offset', 'slack'], Schema.Finite),
    addedWidths: Schema.Record(Schema.String, Schema.Finite),
}) {
    static readonly natural = (runs: Array.NonEmptyReadonlyArray<Styled>) => Justification.measureWidth(Array.map(itemize(runs).items, Struct.get('item')));
    static readonly of = (runs: Array.NonEmptyReadonlyArray<Styled>, width: number, last = false): Line => {
        const { text, direction, items } = itemize(runs);
        const alignment = Array.headNonEmpty(runs).settings.resolveLineAlignment({ last, single: Span.words(text).length <= 1 });
        const { runs: justified, addedWidths } = Justification.justify(Array.map(items, Struct.get('item')), width, alignment === 'justified');
        const slack = width - Math.sumPrecise(justified.map(({ shaped }) => shaped.advance));
        return Line.make({
            runs: Array.zipWith(justified, items, (run, { level }) => ({ ...run, level })),
            direction,
            offset: slack * Direction.toLeftFraction(direction, ALIGNMENT_OFFSET[alignment]),
            slack,
            addedWidths,
        });
    };

    get advance() {
        return Math.sumPrecise(this.runs.map(({ shaped }) => shaped.advance));
    }
    get extents() {
        const visual = Bidi.reorderVisual(this.runs.map(Struct.get('level'))).map((index) => Array.getUnsafe(this.runs, index));
        const [, boxes] = Array.mapAccum(visual, this.offset, (left, { shaped }) => [left + shaped.advance, Option.map(shaped.extents, (box) => ({ ...box, minX: box.minX + left, maxX: box.maxX + left }))] as const);
        return ShapedText.enclose(Array.getSomes(boxes));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const itemize = (runs: Array.NonEmptyReadonlyArray<Styled>) => {
    const [, placed] = Array.mapAccum(runs, 0, (at, { face, run, settings }) => {
        const formatted = ShapedText.formatDigits(run, settings);
        const span = Option.getOrElse(formatted.item, () => Span.of(formatted.text));
        const line = Span.make({ start: at, end: at + span.length });
        const resolved = Option.isSome(settings.numberingSystem) ? TextStyle.make({ ...settings, numberingSystem: Option.none() }) : settings;
        return [line.end, { face, run: formatted, settings: resolved, span, line }] as const;
    });
    const text = placed.map(({ run, span }) => span.slice(run.text)).join('');
    const kerns = placed.flatMap(({ run, span, line }) => run.kerns.filter(({ index }) => span.contains(index)).map((row) => ({ ...row, index: row.index - span.start + line.start })));
    const overrides = Array.filterMap(placed, ({ run, line }) => Option.match(run.direction, { onNone: () => Result.failVoid, onSome: (overriding) => Result.succeed({ span: line, direction: overriding }) }));
    const bidi = Bidi.resolve(text, Array.headNonEmpty(runs).settings.direction, overrides).resetLine();
    const items = Array.flatMap(placed, ({ face, run, settings, span, line }) =>
        Array.map(Array.match(bidi.splitRuns(line), { onEmpty: () => Array.of({ span: line, level: bidi.baseLevel, direction: bidi.base }), onNonEmpty: Function.identity }), ({ span: cut, level, direction }) => {
            const item = Span.make({ start: span.start + cut.start - line.start, end: span.start + cut.end - line.start });
            const touching = kerns.filter(({ index, length }) => index - 1 < cut.end && cut.start < index + length).map((row) => ({ ...row, index: row.index - line.start + span.start }));
            return { level, item: { face, settings, run: { ...run, item: Option.some(item), direction: Option.some(direction), kerns: touching }, scriptFamily: ScriptFamily.of(item.slice(run.text)) } };
        }),
    );
    return { text, direction: bidi.base, items };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
