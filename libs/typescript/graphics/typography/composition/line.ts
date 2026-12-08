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

const Placement = { ...Struct.Record(['level', 'source'], Schema.Natural), span: Span };
const Run = Schema.Union([
    Schema.TaggedStruct('Shaped', { shaped: ShapedText, face: Face, font: Face.fields.font, ratios: Schema.Struct(Struct.Record(Struct.keys(ParagraphStyle.fields.spacing.schema.fields), Schema.Finite)), ...Placement }),
    Schema.TaggedStruct('Inline', { width: Box.Extent, ...Struct.Record(['ascent', 'descent'], Schema.Finite), ...Placement }).check(Schema.makeFilter(({ ascent, descent }) => ascent + descent >= 0, { expected: 'ascent + descent >= 0' })),
]).pipe(Schema.toTaggedUnion('_tag'));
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
    static readonly #advance = Run.match({ Shaped: ({ shaped }) => Math.max(0, Math.sumPrecise(shaped.glyphs.map(Struct.get('xAdvance')))), Inline: Struct.get('width') });

    advance() {
        return Math.sumPrecise(this.runs.map(Line.#advance));
    }
    extents() {
        return Box.unionAll(
            this.placed().flatMap(({ run, left, right }) =>
                Run.match(run, {
                    Shaped: ({ shaped }) => Option.toArray(shaped.extents()).map((box) => Box.make({ ...box, x: box.x + left })),
                    Inline: ({ ascent, descent }) => [Box.fromBounds({ minX: left, maxX: right, minY: -descent, maxY: ascent })],
                }).filter((box) => !box.isEmpty),
            ),
        );
    }
    placed() {
        const order = BidiInfo.reorder(this.runs);
        const visual = Array.map(this.runs, (_, at) => Array.getUnsafe(order, at));
        return Array.mapAccum(visual, this.offset, (left, run) => {
            const right = left + Line.#advance(run);
            const glyphs = Run.match(run, { Shaped: ({ shaped }) => Array.mapAccum(shaped.glyphs, left, (pen, glyph) => [pen + glyph.xAdvance, { ...glyph, pen }] as const)[1], Inline: () => [] });
            return [right, { run, left, right, glyphs }] as const;
        })[1];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
