import { Box } from '@rasm/vector/primitives/box';
import { Array, Option, Schema, Struct } from 'effect';
import { Justification } from '#/composition/justification';
import { ShapedText } from '#/shaping/shaped-text';
import { ParagraphStyle } from '#/style/paragraph';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [MODELS] --------------------------------------------------------------------------

const Placement = { level: Schema.Int, source: Schema.Int, span: Span };
const Run = Schema.TaggedUnion({
    Shaped: { shaped: ShapedText, ratios: Schema.Struct(Struct.Record(Struct.keys(ParagraphStyle.fields.spacing.schema.fields), Schema.Finite)), ...Placement },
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
        return Math.sumPrecise(this.runs.map(Run.match({ Shaped: ({ shaped }) => shaped.advance(), Inline: Struct.get('width') })));
    }
    extents() {
        const [, boxes] = Array.mapAccum(this.visual(), this.offset, (left, run) =>
            Run.match(run, {
                Shaped: ({ shaped }) => [left + shaped.advance(), Option.map(shaped.extents(), (box) => Box.make({ ...box, x: box.x + left }))] as const,
                Inline: ({ width, ascent, descent }) => [left + width, Option.some(Box.make({ x: left, y: -descent, width, height: ascent + descent }))] as const,
            }),
        );
        return Box.unionAll(Array.getSomes(boxes));
    }
    visual() {
        const order = BidiInfo.reorder(this.runs);
        return Array.map(this.runs, (_, at) => Array.getUnsafe(order, at));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
