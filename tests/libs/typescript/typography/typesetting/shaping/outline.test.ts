import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Outline } from '@rasm/typography/shaping/outline';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Layer } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCRIPT_METRICS = new Map([
    [2, 400],
    [3, 5],
    [9, 500],
    [10, 750],
    [11, 125],
    [12, 375],
]);
const RECTANGLES = Face.Source.make({
    data: syntheticFont(
        {
            glyphs: [
                { name: 'A', unicode: 0x41, advance: 625, right: 500, top: 750 },
                { name: 'B', unicode: 0x42, advance: 375, left: 125, right: 250, top: 500 },
                { name: 'a', unicode: 0x61, advance: 500, left: 125, right: 375, top: 500 },
            ],
        },
        { tables: { kern: [0, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, -250], 'OS/2': Array.makeBy(39, (word) => SCRIPT_METRICS.get(word) ?? 0) } },
    ),
});
const FACE_LAYER = Layer.provideMerge(Face.layer(1), Digest.layerWebCrypto);
const rectangle = ([left, bottom, right, top]: readonly [number, number, number, number]) => [Point.of(left, bottom), Point.of(right, bottom), Point.of(right, top), Point.of(left, top), Point.of(left, bottom)];

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Outline', (methods) => {
    methods.effect.each([
        { glyph: 1, bounds: [[0, 0, 0.5, 0.75]] },
        { glyph: 2, bounds: [[0.125, 0, 0.25, 0.5]] },
        { glyph: 4, bounds: [] },
    ] as const)(
        'draws glyph $glyph in em units as its moveto, its linetos, and the lineto back to the start HarfBuzz adds on close, and nothing past the last glyph',
        Effect.fnUntraced(function* ({ glyph, bounds }) {
            const face = yield* Face.open(RECTANGLES);
            assert.deepStrictEqual(Outline.glyph(face, glyph), Path.fromPolygons(bounds.map(rectangle)));
        }),
    );

    methods.effect.each([
        {
            text: 'AB',
            style: CharacterStyle.make({ size: 20 }),
            bounds: [
                [0, 0, 10, 15],
                [10, 0, 12.5, 10],
            ],
        },
        {
            text: 'Aa',
            style: CharacterStyle.make({ size: 20, caps: 'small-caps', smallCapScale: 0.75 }),
            bounds: [
                [0, 0, 10, 15],
                [12.5, 0, 20, 11.25],
            ],
        },
        { text: 'a', style: CharacterStyle.make({ size: 20, position: 'super' }), bounds: [[3.75, 7.5, 6.25, 15]] },
    ] as const)(
        'places each glyph outline of $text at its pen, offset, and scale: the kerned B, the synthesized small capital, the synthesized superscript',
        Effect.fnUntraced(function* ({ text, style, bounds }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text }), style);
            assert.deepStrictEqual(Outline.text(shaped.placed(Point.zero), style.size, face), Path.fromPolygons(bounds.map(rectangle)));
        }),
    );
});
