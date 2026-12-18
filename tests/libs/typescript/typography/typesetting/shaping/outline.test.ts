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
    [9, 500],
    [10, 500],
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

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Outline', (methods) => {
    methods.effect.each([
        {
            glyph: 1,
            rings: [
                [
                    [0, 0],
                    [0.5, 0],
                    [0.5, 0.75],
                    [0, 0.75],
                    [0, 0],
                ],
            ],
        },
        {
            glyph: 2,
            rings: [
                [
                    [0.125, 0],
                    [0.25, 0],
                    [0.25, 0.5],
                    [0.125, 0.5],
                    [0.125, 0],
                ],
            ],
        },
        { glyph: 4, rings: [] },
    ])(
        'draws glyph $glyph in em units as its moveto, its linetos, and the lineto back to the start HarfBuzz adds on close, and nothing past the last glyph',
        Effect.fnUntraced(function* ({ glyph, rings }) {
            const face = yield* Face.open(RECTANGLES);
            assert.deepStrictEqual(Outline.glyph(face, glyph), Path.fromPolygons(rings.map((ring) => ring.map(Point.fromTuple))));
        }),
    );

    methods.effect.each([
        {
            text: 'AB',
            style: CharacterStyle.make({ size: 20 }),
            rings: [
                [
                    [0, 0],
                    [10, 0],
                    [10, 15],
                    [0, 15],
                    [0, 0],
                ],
                [
                    [10, 0],
                    [12.5, 0],
                    [12.5, 10],
                    [10, 10],
                    [10, 0],
                ],
            ],
        },
        {
            text: 'Aa',
            style: CharacterStyle.make({ size: 20, caps: 'small-caps', smallCapScale: 0.75 }),
            rings: [
                [
                    [0, 0],
                    [10, 0],
                    [10, 15],
                    [0, 15],
                    [0, 0],
                ],
                [
                    [12.5, 0],
                    [20, 0],
                    [20, 11.25],
                    [12.5, 11.25],
                    [12.5, 0],
                ],
            ],
        },
        {
            text: 'a',
            style: CharacterStyle.make({ size: 20, position: 'super' }),
            rings: [
                [
                    [1.25, 7.5],
                    [3.75, 7.5],
                    [3.75, 12.5],
                    [1.25, 12.5],
                    [1.25, 7.5],
                ],
            ],
        },
    ])(
        'places each glyph outline of $text at its pen, offset, and scale: the kerned B, the synthesized small capital, the synthesized superscript',
        Effect.fnUntraced(function* ({ text, style, rings }) {
            const face = yield* Face.open(RECTANGLES);
            const shaped = ShapedText.of(face, ShapedText.Run.make({ text }), style);
            assert.deepStrictEqual(Outline.text(shaped.placed(Point.zero), style.size, face), Path.fromPolygons(rings.map((ring) => ring.map(Point.fromTuple))));
        }),
    );
});
