import { Region } from '@rasm/vector/painting/region';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Match, Result, Schema } from 'effect';
import type { Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OUTLINES = new WeakMap<Font, Map<number, Path>>();

// --- [MODELS] --------------------------------------------------------------------------

const Drawn = Schema.Union([
    Schema.Struct({ type: Schema.Literal('M'), values: Schema.Tuple([Schema.Finite, Schema.Finite]) }),
    Schema.Struct({ type: Schema.Literal('L'), values: Schema.Tuple([Schema.Finite, Schema.Finite]) }),
    Schema.Struct({ type: Schema.Literal('Q'), values: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) }),
    Schema.Struct({ type: Schema.Literal('C'), values: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) }),
    Schema.Struct({ type: Schema.Literal('Z'), values: Schema.Tuple([]) }),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const command = Match.type<typeof Drawn.Type>().pipe(
    Match.discriminatorsExhaustive('type')({
        M: ({ values: [x, y] }) => Path.Command.Move({ to: Point.of(x, y) }),
        L: ({ values: [x, y] }) => Path.Command.Line({ to: Point.of(x, y) }),
        Q: ({ values: [cx, cy, x, y] }) => Path.Command.Quad({ control: Point.of(cx, cy), to: Point.of(x, y) }),
        C: ({ values: [c1x, c1y, c2x, c2y, x, y] }) => Path.Command.Cubic({ control1: Point.of(c1x, c1y), control2: Point.of(c2x, c2y), to: Point.of(x, y) }),
        Z: () => Path.Command.Close(),
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Outline = {
    glyph: ({ font, unitsPerEm }: Pick<Face, 'font' | 'unitsPerEm'>, glyph: number): Path =>
        OUTLINES.getOrInsertComputed(font, () => new Map()).getOrInsertComputed(glyph, () => Path.fromCommands(Array.filterMap(font.glyphToJson(glyph), (drawn) => Result.map(Schema.decodeUnknownResult(Drawn)(drawn), command))).map((point) => Point.scale(point, 1 / unitsPerEm))),
    text: (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm'>): Path =>
        Path.concat(...Array.mapAccum(shaped.glyphs, Point.zero, (pen, placed) => [Point.add(pen, Point.of(placed.xAdvance, placed.yAdvance)), Outline.glyph(face, placed.glyph).map(({ x, y }) => Point.of(pen.x + placed.xOffset + x * shaped.size * placed.scale, pen.y + placed.yOffset + y * shaped.size))])[1]),
    region: (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm'>): Region => Region.of(Outline.text(shaped, face), 'nonzero').resolved(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Outline };
