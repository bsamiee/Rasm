import { gzipSync } from 'node:zlib';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Paint } from '@rasm/typography/font/paint';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('glyph Paint', (methods) => {
    methods.effect(
        'paints COLRv0 and gzipped SVG glyphs and returns none for unpainted glyphs',
        Effect.fnUntraced(function* () {
            const colorFace = yield* Face.open(
                Face.Source.make({
                    data: syntheticFont({
                        palettes: [
                            ['#ff0000', '#0000ff'],
                            ['#00ff00', '#ffff00'],
                        ],
                        layers: new Map([
                            [
                                1,
                                [
                                    { glyph: 1, paletteIndex: 0 },
                                    { glyph: 2, paletteIndex: 1 },
                                ],
                            ],
                        ]),
                    }),
                }),
            );
            const painted = yield* Paint.of(colorFace, 1, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
            assert.strictEqual(Option.getOrThrow(painted)._tag, 'Group');

            const gzSvg = gzipSync('<svg xmlns="http://www.w3.org/2000/svg"><rect width="100" height="100"/></svg>');
            const svgFace = yield* Face.open(Face.Source.make({ data: syntheticFont({}, { tables: { 'SVG ': [0, 0, 10, 0, 0, 1, 1, 1, 0, 14, 0, gzSvg.byteLength, gzSvg] } }) }));
            const svgPaint = yield* Paint.of(svgFace, 1, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
            assert.strictEqual(Option.getOrThrow(svgPaint)._tag, 'Transform');
            const nonePaint = yield* Paint.of(svgFace, 2, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
            assert.isTrue(Option.isNone(nonePaint));
        }),
    );
});
