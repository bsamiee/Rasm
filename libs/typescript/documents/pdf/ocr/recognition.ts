import { BidiInfo } from '@rasm/typography/text/bidi';
import { Span } from '@rasm/typography/text/span';
import { Box } from '@rasm/vector/primitives/box';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Option, Order, Schema, Struct } from 'effect';
import { Raster } from '#/content/raster';

// --- [MODELS] --------------------------------------------------------------------------

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));

const Index = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));

const Extent = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));

class Word extends Schema.Opaque<Word>()(Schema.Struct({ text: Schema.NonEmptyString, quad: Quad, confidence: Unit })) {}

class Line extends Schema.Opaque<Line>()(Schema.Struct({ words: Schema.NonEmptyArray(Word), confidence: Unit })) {}

class Cell extends Schema.Opaque<Cell>()(Schema.Struct({ row: Index, column: Index, rowSpan: Extent, columnSpan: Extent, header: Schema.Boolean, bounds: Box, lines: Schema.Array(Line) })) {}

const Block = Schema.TaggedUnion({
    Heading: { level: Schema.Literals([1, 2, 3, 4, 5, 6]), lines: Schema.Array(Line) },
    Paragraph: { lines: Schema.Array(Line) },
    Code: { lines: Schema.Array(Line) },
    Figure: { lines: Schema.Array(Line) },
    Artifact: { lines: Schema.Array(Line) },
    List: { items: Line.pipe(Schema.Array, Schema.Array) },
    Table: { cells: Schema.Array(Cell) },
    Formula: { latex: Schema.Option(Schema.String), lines: Schema.Array(Line) },
});

const passages = Block.matchOrElse({ List: ({ items }): readonly (readonly Line[])[] => items, Table: ({ cells }) => cells.map(Struct.get('lines')) }, ({ lines }) => [lines]);

class Recognition extends Schema.Class<Recognition, { readonly brand: unique symbol }>('Recognition')({
    width: Raster.Bitmap.fields.width,
    height: Raster.Bitmap.fields.height,
    rotation: Schema.Literals([0, 90, 180, 270]),
    blocks: Schema.Array(Block),
}) {
    // --- [SCHEMAS]

    static readonly Word = Word;
    static readonly Line = Line;
    static readonly Cell = Cell;
    static readonly Block = Block;

    // --- [GRAPHEMES]

    static readonly graphemes = (text: string): readonly { readonly text: string; readonly slot: number }[] => {
        const ranks = Array.sortWith(
            BidiInfo.of(text, Option.none())
                .visual(Span.of(text))
                .map((unit, rank) => ({ unit, rank })),
            Struct.get('unit'),
            Order.Number,
        ).map(Struct.get('rank'));
        const clusters = Span.graphemes(text).map((span) => ({
            text: span.slice(text),
            rank: Array.min(
                Array.makeBy(span.length, (unit) => Array.getUnsafe(ranks, span.start + unit)),
                Order.Number,
            ),
        }));
        const order = Array.sortWith(clusters, Struct.get('rank'), Order.Number);
        return clusters.map((cluster) => ({ text: cluster.text, slot: order.indexOf(cluster) }));
    };

    // --- [READING]

    text(): string {
        return this.blocks
            .flatMap(passages)
            .map((lines) => `${lines.map((line) => `${line.words.map(Struct.get('text')).join(' ')}\n`).join('')}\n`)
            .join('');
    }
    lines(): readonly Line[] {
        return this.blocks.flatMap(passages).flat();
    }
    words(): readonly Word[] {
        return this.lines().flatMap(Struct.get('words'));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recognition };
