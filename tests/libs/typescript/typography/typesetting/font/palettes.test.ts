import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SRGB = Color.gamuts.sRGB.space;
const RED = Color.of(SRGB, [1, 0, 0]);
const BLUE = Color.of(SRGB, [0, 0, 1]);
const GREEN = Color.of(SRGB, [0, 1, 0]);
const YELLOW = Color.of(SRGB, [1, 1, 0]);
const WHITE = Color.of(SRGB, [1, 1, 1]);
const LABELLED = Face.Source.make({
    data: syntheticFont(
        {},
        { names: { 1: 'Palettes', 2: 'Regular', 6: 'Palettes-Regular', 256: 'Daylight', 257: 'Ink', 258: 'Accent' }, tables: { CPAL: [1, 2, 2, 4, 0, 28, 0, 2, 0, 44, 0, 52, 0, 56, Uint8Array.of(0, 0, 0xff, 0xff, 0xff, 0, 0, 0xff, 0, 0xff, 0, 0xff, 0, 0xff, 0xff, 0xff), 0, 1, 0, 2, 256, 0xff_ff, 257, 258] } },
    ),
});
const GRAYS = Face.Source.make({ data: syntheticFont({ palettes: [['#000000'], ['#ffffff']] }) });
const FACE_LAYER = Layer.provideMerge(Face.layer(2), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Palettes', (methods) => {
    methods.effect(
        'decodes CPAL version 1 palette labels, entry labels, and light and dark background flags, a 0xFFFF label naming nothing',
        Effect.fnUntraced(function* () {
            const { palettes, entries } = (yield* Face.open(LABELLED)).palettes;
            assert.deepStrictEqual(
                { palettes, entries },
                {
                    palettes: [
                        { name: Option.some('Daylight'), colors: [RED, BLUE], usable: { light: true, dark: false } },
                        { name: Option.none(), colors: [GREEN, YELLOW], usable: { light: false, dark: true } },
                    ],
                    entries: [{ name: Option.some('Ink') }, { name: Option.some('Accent') }],
                },
            );
        }),
    );

    methods.effect.each([
        { selection: {}, colors: [RED, BLUE] },
        { selection: { base: 1 }, colors: [GREEN, YELLOW] },
        { selection: { base: 2 }, colors: [RED, BLUE] },
        { selection: { base: 'dark' as const }, colors: [GREEN, YELLOW] },
        { selection: { base: 'light' as const }, colors: [RED, BLUE] },
        { selection: { base: 1, overrides: new Map([[0, WHITE]]) }, colors: [WHITE, YELLOW] },
        { selection: { base: 1, overrides: new Map([[2, WHITE]]) }, colors: [GREEN, YELLOW] },
    ])(
        'selects the CPAL colors font-palette $selection names, palette 0 past the last palette and overrides past the last entry ignored',
        Effect.fnUntraced(function* ({ selection, colors }) {
            assert.deepStrictEqual((yield* Face.open(LABELLED)).palettes.select(selection), colors);
        }),
    );

    methods.effect.each([
        {
            mix: [
                { palette: { base: 0 }, weight: 0.75 },
                { palette: { base: 1 }, weight: 0.25 },
            ] as const,
            gray: 0.1314994,
            alpha: 1,
        },
        { mix: [{ palette: { base: 0 }, weight: 0.75 }, { palette: { base: 1 } }] as const, gray: 0.1314994, alpha: 1 },
        {
            mix: [
                { palette: { base: 0 }, weight: 0.3 },
                { palette: { base: 1 }, weight: 0.2 },
            ] as const,
            gray: 0.2806042,
            alpha: 0.5,
        },
    ])(
        'mixes black into white by $mix in OKLab as palette-mix() does, a weight sum under 1 scaling alpha',
        Effect.fnUntraced(function* ({ mix, gray, alpha }, context) {
            const mixed = (yield* Face.open(GRAYS)).palettes.select({ mix });
            const nearGray: unknown = context.expect.closeTo(gray, 6);

            context.expect(mixed.map((color) => ({ coords: color.to(SRGB).coords, alpha: color.alpha }))).toStrictEqual([{ coords: [nearGray, nearGray, nearGray], alpha }]);
        }),
    );
});
