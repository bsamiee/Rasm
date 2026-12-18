import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Effect, Layer } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('CPAL palettes', (methods) => {
    methods.effect(
        'selects and mixes CPAL palettes',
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
            assert.strictEqual(colorFace.palettes.palettes.length, 2);
            const [firstEntry] = colorFace.palettes.select({ base: 0 });
            const [mixedEntry] = colorFace.palettes.select({
                mix: [
                    { palette: { base: 0 }, weight: 0.5 },
                    { palette: { base: 1 }, weight: 0.5 },
                ],
            });
            assert.isDefined(firstEntry);
            assert.isDefined(mixedEntry);
            assert.isFalse(mixedEntry.equals(firstEntry));
        }),
    );
});
