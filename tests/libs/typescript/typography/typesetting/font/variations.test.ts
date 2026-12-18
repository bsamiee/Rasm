import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Variations } from '@rasm/typography/font/variations';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, Layer, Number, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER = Face.Source.make({ data: readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'))) });
const GOOGLE_SANS_FLEX = Face.Source.make({ data: readFileSync(new URL(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2'))) });
const AXIS_VALUES = Face.Source.make({
    data: syntheticFont(
        {},
        {
            names: { 1: 'Axis Values', 2: 'Regular', 6: 'AxisValues-Regular', 256: 'Weight', 257: 'Italic', 260: 'Regular', 261: 'Bold', 262: 'Roman', 263: 'Bold Italic', 264: 'Light', 299: 'Normal' },
            tables: { STAT: [1, 1, 8, 2, 0, 20, 5, 0, 36, 299, 'wght', 256, 0, 'ital', 257, 1, 10, 22, 42, 58, 78, 1, 0, 2, 260, 400, 0, 2, 0, 0, 261, 700, 0, 650, 0, 750, 0, 3, 1, 2, 262, 0, 0, 1, 0, 4, 2, 0, 263, 0, 700, 0, 1, 1, 0, 1, 0, 1, 264, 300, 0] },
        },
    ),
});
const FACE_LAYER = Layer.provideMerge(Face.layer(3), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Variations', (methods) => {
    methods.effect.prop(
        'maps any CSS font-weight onto the wght axis of Inter, clamped to its fvar range 100 to 900, and no other axis',
        { weight: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 1000 })) },
        Effect.fnUntraced(function* ({ weight }) {
            const inter = yield* Face.open(INTER);
            assert.deepStrictEqual(Variations.resolve(inter, CharacterStyle.make({ weight })), { wght: Number.clamp(weight, { minimum: 100, maximum: 900 }) });
        }),
    );

    methods.effect.each([
        { weight: 700, width: 10, slope: { _tag: 'Oblique' as const, angle: 12 }, size: 24, opticalSizing: 'auto' as const, variations: {}, coordinates: { wght: 700, wdth: 25, slnt: -10, opsz: 24 } },
        { weight: 400, width: 100, slope: { _tag: 'Oblique' as const, angle: 6 }, size: 12, opticalSizing: 'auto' as const, variations: {}, coordinates: { wght: 400, wdth: 100, slnt: -6, opsz: 12 } },
        { weight: 400, width: 100, slope: { _tag: 'Italic' as const, slant: Option.none() }, size: 12, opticalSizing: 'auto' as const, variations: {}, coordinates: { wght: 400, wdth: 100, slnt: -10, opsz: 12 } },
        { weight: 400, width: 100, slope: { _tag: 'Normal' as const }, size: 200, opticalSizing: 'auto' as const, variations: {}, coordinates: { wght: 400, wdth: 100, slnt: 0, opsz: 144 } },
        { weight: 400, width: 100, slope: { _tag: 'Normal' as const }, size: 12, opticalSizing: 'none' as const, variations: {}, coordinates: { wght: 400, wdth: 100, slnt: 0 } },
        { weight: 700, width: 100, slope: { _tag: 'Normal' as const }, size: 12, opticalSizing: 'auto' as const, variations: { wght: 250, GRAD: 50 }, coordinates: { wght: 250, wdth: 100, slnt: 0, opsz: 12 } },
    ])(
        'resolves weight $weight, width $width, $slope._tag slope, size $size, optical sizing $opticalSizing, and variations $variations to Google Sans Flex coordinates $coordinates',
        Effect.fnUntraced(function* ({ weight, width, slope, size, opticalSizing, variations, coordinates }) {
            const flex = yield* Face.open(GOOGLE_SANS_FLEX);
            assert.deepStrictEqual(Variations.resolve(flex, CharacterStyle.make({ weight, width, slope, size, opticalSizing, variations })), coordinates);
        }),
    );

    methods.effect.each([
        { coordinates: { wght: 400, ital: 0 }, name: Option.some('Normal') },
        { coordinates: { wght: 700, ital: 0 }, name: Option.some('Bold') },
        { coordinates: { wght: 650, ital: 0 }, name: Option.some('Bold') },
        { coordinates: { wght: 649, ital: 0 }, name: Option.none() },
        { coordinates: { wght: 700, ital: 1 }, name: Option.some('Bold Italic') },
        { coordinates: { wght: 300, ital: 0 }, name: Option.none() },
    ])(
        'names $coordinates $name from STAT axis values, eliding elidable values, falling back to the elided fallback name, and ignoring older-sibling values',
        Effect.fnUntraced(function* ({ coordinates, name }) {
            const face = yield* Face.open(AXIS_VALUES);
            assert.deepStrictEqual(Variations.name(face, coordinates), name);
        }),
    );

    methods.effect.each([
        { wght: 100, name: 'Thin' },
        { wght: 700, name: 'Bold' },
    ])(
        'names Inter at wght $wght by the subfamily name of its fvar named instance, $name',
        Effect.fnUntraced(function* ({ wght, name }) {
            const inter = yield* Face.open(INTER);
            assert.deepStrictEqual(Variations.name(inter, { wght }), Option.some(name));
        }),
    );
});
