import { Box } from '@rasm/vector/primitives/box';
import { Array, Option, Schema, Struct } from 'effect';
import { Justification } from '#/composition/justification';
import { Face } from '#/font/face';
import { ShapedText } from '#/shaping/shaped-text';
import { ParagraphStyle } from '#/style/paragraph';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [MODELS] --------------------------------------------------------------------------

const Placement = { level: Schema.Int, source: Schema.Int, span: Span };
const Run = Schema.TaggedUnion({
    Shaped: { shaped: ShapedText, face: Face, font: Face.fields.font, ratios: Schema.Struct(Struct.Record(Struct.keys(ParagraphStyle.fields.spacing.schema.fields), Schema.Finite)), ...Placement },
    Inline: { ...Struct.Record(['width', 'ascent', 'descent'], Schema.Finite), ...Placement },
});
class Line extends Schema.Class<Line, { readonly brand: unique symbol }>('Line')({
    runs: Schema.NonEmptyArray(Run),
    direction: Direction,
    ...Struct.Record(['offset', 'slack', 'ascent', 'descent', 'overflow'], Schema.Finite),
    ratio: Schema.OptionFromOptionalKey(Schema.Finite),
    ...Struct.Record(['hyphenated', 'overfull'], Schema.Boolean),
    addedWidths: Schema.Record(Justification.Mechanism, Schema.Finite),
    hang: Schema.Struct(Struct.Record(['start', 'end'], Schema.Finite)),
}) {
    static readonly Run = Run;

    advance() {
        return Math.sumPrecise(this.runs.map(advance));
    }
    extents() {
        return Box.unionAll(
            Array.getSomes(
                this.placed().map(({ run, left }) =>
                    Run.match(run, {
                        Shaped: ({ shaped }) => Option.map(shaped.extents(), (box) => Box.make({ ...box, x: box.x + left })),
                        Inline: ({ width, ascent, descent }) => Option.some(Box.make({ x: left, y: -descent, width, height: ascent + descent })),
                    }),
                ),
            ),
        );
    }
    placed() {
        return Array.mapAccum(this.visual(), this.offset, (left, run) => [left + advance(run), { run, left }] as const)[1];
    }
    visual() {
        const order = BidiInfo.reorder(this.runs);
        return Array.map(this.runs, (_, at) => Array.getUnsafe(order, at));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const advance = Run.match({ Shaped: ({ shaped }) => shaped.advance(), Inline: Struct.get('width') });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
