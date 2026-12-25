import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Data, Effect, Number, Order, type Record, Schema, Struct } from 'effect';
import { Line } from '#/composition/line';
import { Paragraph } from '#/paragraph';
import { ParagraphStyle } from '#/style/paragraph';
import { TextDirection } from '#/text/direction';
import { withDefault } from '#/with-default';

// --- [VALUES] --------------------------------------------------------------------------

const SIDES = { start: 0, center: 0.5, end: 1 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ measure: Box.Extent, layouts: Schema.NonEmptyArray(Schema.Union([Schema.Struct({ gap: Box.Extent }), Schema.Struct({ indent: Box.Extent, sides: Schema.NonEmptyArray(Schema.Literals(Struct.keys(SIDES))).pipe(withDefault(Effect.succeed(['start', 'end']))) })])) });
class Verse extends Data.Class<{ readonly width: number; readonly hemistichs: Array.NonEmptyReadonlyArray<{ readonly line: Line; readonly row: number; readonly baseline: number; readonly indents: Record.ReadonlyRecord<'start' | 'end', number> }> }> {
    static readonly Options = Options;
    static readonly of = (hemistichs: Array.NonEmptyReadonlyArray<Paragraph>, options: (typeof Options)['Encoded']) => {
        const { measure, layouts } = decodeOptions(options);
        const widest = Number.ReducerMax.combineAll(hemistichs.map((hemistich) => hemistich.measure(Infinity).width));
        const bounded = Array.map(layouts, (layout) => {
            const { gap, across, indent, sides } = 'gap' in layout ? { gap: layout.gap, across: 2, indent: 0, sides: ['center'] as const } : { ...layout, gap: 0, across: 1 };
            const fractions = Array.sort(Array.dedupe(Array.map(sides, (side) => SIDES[side])), Order.Number);
            const steps = Array.window(fractions, 2).map(([low, high]) => measure - indent / (high - low));
            return { across, gap, sides, bound: Number.ReducerMin.combineAll([(measure - (across - 1) * gap) / across, ...steps]) };
        });
        const { across, gap, sides, bound } = bounded.find((layout) => widest <= layout.bound) ?? Array.lastNonEmpty(bounded);
        const width = Number.clamp(bound, { minimum: 0, maximum: widest });
        const direction = Array.headNonEmpty(hemistichs).bidi.base();
        const alignment = ParagraphStyle.Alignment.cases.Justified.make({ last: 'justified' });
        const rows = Array.map(Array.chunksOf(hemistichs, across), (row, at) => {
            const lines = Array.map(row, (hemistich, column) => {
                const inset = SIDES[Array.getUnsafe(sides, at % sides.length)] * (measure - row.length * width - (row.length - 1) * gap) + column * (width + gap);
                const [start, end] = TextDirection.toVisual(hemistich.bidi.base(), ...TextDirection.toVisual(direction, inset, measure - inset - width));
                const restyled = new Paragraph({ ...hemistich, style: ParagraphStyle.make({ ...hemistich.style, alignment, indent: { first: 0, start, end } }) });
                return { line: Array.headNonEmpty(restyled.compose(measure, { breaks: [hemistich.source.length] })), row: at, indents: { start, end } };
            });
            return { lines, ...Line.tallest.combineAll(lines.map(Struct.get('line'))) };
        });
        const [, stacked] = Array.mapAccum(rows, 0, (top, { lines, ascent, descent }) => [top + ascent + descent, Array.map(lines, (line) => ({ ...line, baseline: top + ascent }))] as const);
        return new Verse({ width, hemistichs: Array.flatten(stacked) });
    };

    outline() {
        return Path.concat(...this.hemistichs.map(({ line, baseline }) => line.outline().map(({ x, y }) => Point.of(x, baseline - y))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOptions = Schema.decodeSync(Options);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Verse };
