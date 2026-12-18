import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Variations } from '@rasm/typography/font/variations';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const GOOGLE_SANS_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Variations resolution and naming', (methods) => {
    methods.effect(
        'names STAT axis value matches and falls back when all matched values are elidable',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(
                Face.Source.make({
                    data: syntheticFont(
                        {},
                        {
                            names: { 1: 'TablesProbe', 2: 'Regular', 6: 'TablesProbe-Regular', 256: 'Weight', 257: 'Italic', 260: 'Regular', 261: 'Bold', 262: 'Roman', 263: 'Bold Italic', 264: 'Light', 299: 'Fallback' },
                            tables: { STAT: [1, 1, 8, 2, 0, 20, 5, 0, 36, 299, 'wght', 256, 0, 'ital', 257, 1, 10, 22, 42, 58, 78, 1, 0, 2, 260, 400, 0, 2, 0, 0, 261, 700, 0, 650, 0, 750, 0, 3, 1, 2, 262, 0, 0, 1, 0, 4, 2, 0, 263, 0, 700, 0, 1, 1, 0, 1, 0, 1, 264, 300, 0] },
                        },
                    ),
                }),
            );
            assert.strictEqual(Option.getOrUndefined(Variations.name(face, { wght: 400, ital: 0 })), 'Fallback');
            assert.strictEqual(Option.getOrUndefined(Variations.name(face, { wght: 700, ital: 1 })), 'Bold Italic');
        }),
    );

    methods.effect(
        'clamps style axis values to face axis ranges and resolves named instances',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            const interClamped = Variations.resolve(inter, CharacterStyle.make({ weight: 1000 }));
            const interWght = inter.axes.find((axis) => axis.tag === 'wght');
            assert.isDefined(interWght);
            assert.strictEqual(interClamped['wght'], interWght.max);

            const flex = yield* Face.open(Face.Source.make({ data: GOOGLE_SANS_WOFF2 }));
            const resolved = Variations.resolve(flex, CharacterStyle.make({ weight: 700, width: 10, slope: { _tag: 'Oblique', angle: 12 }, size: 24 }));
            const wdthAxis = flex.axes.find((axis) => axis.tag === 'wdth');
            assert.isDefined(wdthAxis);
            assert.strictEqual(resolved['wdth'], wdthAxis.min);
            assert.isTrue(Option.isSome(Variations.name(flex, { wght: 400 })));
        }),
    );
});
