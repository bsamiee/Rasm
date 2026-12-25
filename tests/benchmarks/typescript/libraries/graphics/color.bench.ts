import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Workload } from '@rasm/bench/workload';
import { Color } from '@rasm/color/color';
import { GamutBoundary } from '@rasm/color/icc/gamut-boundary';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { dominantColors } from '@rasm/color/image/dominant-colors';
import { Lut } from '@rasm/color/image/lut';
import { Raster } from '@rasm/color/image/raster';
import { Pigment } from '@rasm/color/spectral/pigment';
import { material } from '@rasm/color/theme/material';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, Number, Record, Result, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const LINEAR_SRGB_TO_P3 = [
    [0.8224621, 0.177538, 0],
    [0.0331941, 0.9668058, 0],
    [0.0170827, 0.0723974, 0.9105199],
];
const WCAG_LUMINANCE = [0.2126, 0.7152, 0.0722];
const CIELAB_VOLUME_OF_SRGB = 832_870;
const AFFINE_GRADE = [
    { weights: [0.8, 0.1, 0], offset: 0.05 },
    { weights: [0, 0.9, 0.05], offset: 0 },
    { weights: [0.2, 0, 0.6], offset: 0.1 },
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const dot = (left: readonly number[], right: readonly number[]) => Number.sumAll(Array.zipWith(left, right, Number.multiply));

const linear = (value: number) => (value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4);

const displayP3 = (rgb: readonly number[]) =>
    LINEAR_SRGB_TO_P3.map((row) => {
        const light = dot(row, rgb.map(linear));
        return light <= 0.0031308 ? light * 12.92 : 1.055 * light ** (1 / 2.4) - 0.055;
    });

const graded = (rgb: readonly number[]) => AFFINE_GRADE.map(({ weights, offset }) => dot(weights, rgb) + offset);

const coordinates = ({ coords }: Color) => coords.map((coord) => coord ?? 0);

const affineLut = (size: number) =>
    Result.getOrThrow(
        Lut.of(
            (color) => {
                const [r = 0, g = 0, b = 0] = graded(coordinates(color));
                return Color.of(spaces.P3, [r, g, b]);
            },
            { input: spaces.sRGB, output: spaces.P3, size },
        ),
    );

const contrast = (left: readonly number[], right: readonly number[]) => {
    const first = dot(WCAG_LUMINANCE, left.map(linear));
    const second = dot(WCAG_LUMINANCE, right.map(linear));
    return (Math.max(first, second) + 0.05) / (Math.min(first, second) + 0.05);
};

const assertPixels = (output: Raster, source: Raster, { expected, tolerance }: { readonly expected: (rgb: readonly number[]) => readonly number[]; readonly tolerance: number }) => {
    assert.deepStrictEqual([output.width, output.height, output.space, output.data.length], [source.width, source.height, spaces.P3, source.data.length]);
    assert.isTrue(
        Array.makeBy(257, (slot) => 4 * Math.floor((slot * (source.width * source.height - 1)) / 256)).every((base) => {
            const [r = 0, g = 0, b = 0, alpha] = source.data.subarray(base, base + 4);
            return output.data[base + 3] === alpha && expected([r / 255, g / 255, b / 255]).every((channel, offset) => Math.abs(channel * 255 - (output.data[base + offset] ?? globalThis.Number.NaN)) <= tolerance);
        }),
    );
};

// --- [FIXTURES] ------------------------------------------------------------------------

const CLUSTERS = [
    { center: [200, 40, 40], share: 5 },
    { center: [40, 160, 60], share: 4 },
    { center: [40, 60, 190], share: 3 },
    { center: [220, 200, 60], share: 2 },
    { center: [120, 120, 120], share: 1 },
];

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/color', () => {
    it('raster color conversion', { timeout: 900_000 }, async ({ bench, random }) => {
        const lut = affineLut(33);
        using transform = Result.getOrThrow(Result.all([IccProfile.builtin('*sRGB'), IccProfile.decode(readFileSync(join(import.meta.dirname, 'fixtures', 'DisplayP3-v4.icc')))]).pipe(Result.flatMap((profiles) => IccTransform.of(profiles, { buildLut: true }))));
        await Workload.measure(
            bench,
            [16_384, 262_144].map((pixels) => [pixels, Raster.make({ width: Math.sqrt(pixels), height: Math.sqrt(pixels), space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: random.fork(`raster ${pixels}`).bytes(pixels * 4) })] as const),
            (workload) => [
                workload('raster.to pixels', { work: (raster) => raster.to(spaces.P3), verify: (output, raster) => assertPixels(output, raster, { expected: displayP3, tolerance: 1 }), digest: Struct.get('data') }),
                workload('lut.apply pixels', { work: (raster) => lut.apply(raster), verify: (output, raster) => assertPixels(output, raster, { expected: graded, tolerance: 1 }), digest: Struct.get('data') }),
                workload('transform.convertBuffer pixels', {
                    work: (raster) => Result.getOrThrow(transform.convertBuffer(raster)),
                    verify: (output, raster) => {
                        assert.instanceOf(output, Raster);
                        assertPixels(output, raster, { expected: displayP3, tolerance: 3 });
                    },
                    digest: Struct.get('data'),
                }),
            ],
        );
    });

    it('3D LUT sampling', async ({ bench, random }) => {
        const probes = Array.makeBy(32, () => [random.float(), random.float(), random.float()] as const);
        await Workload.measure(
            bench,
            [17, 33].map((side) => [side ** 3, side] as const),
            (workload) => [
                workload('Lut.of nodes', {
                    work: affineLut,
                    verify: (lut, side) => {
                        assert.strictEqual(lut.lattice.data.length, 3 * side ** 3);
                        assert.isTrue(probes.every((rgb) => Array.zipWith(coordinates(lut.apply(Color.of(spaces.sRGB, rgb))), graded(rgb), (actual, expected) => Math.abs(actual - expected) < 1e-9).every(Boolean)));
                    },
                    digest: ({ lattice }) => lattice.data,
                }),
            ],
        );
    });

    it('gamut boundary of a display profile', { timeout: 900_000 }, async ({ bench }) => {
        const profile = Result.getOrThrow(IccProfile.builtin('*sRGB'));
        await Workload.measure(
            bench,
            [33, 101].map((side) => [side ** 3 - (side - 2) ** 3, GamutBoundary.Resolution.make(side)] as const),
            (workload) => [workload('profile.gamut surface colors', { work: (resolution) => Result.getOrThrow(profile.gamut({ resolution })), verify: (boundary) => assert.closeTo(boundary.volume(), CIELAB_VOLUME_OF_SRGB, CIELAB_VOLUME_OF_SRGB / 10), digest: ({ hues }) => hues.map(Struct.get('boundary')) })],
        );
    });

    it('palette extraction from a photograph', { timeout: 900_000 }, async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [4096, 65_536].map((pixels) => {
                const draw = random.fork(`palette ${pixels}`);
                const cycle = CLUSTERS.flatMap(({ center, share }) => Array.replicate(center, share));
                return [
                    pixels,
                    Raster.make({
                        width: Math.sqrt(pixels),
                        height: Math.sqrt(pixels),
                        space: spaces.sRGB,
                        channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
                        data: Uint8Array.from(Array.makeBy(pixels, (index) => Array.getUnsafe(cycle, index % cycle.length)).flatMap((center) => center.map((channel) => channel + draw.int(-8, 8)))),
                    }),
                ] as const;
            }),
            (workload) => [
                workload('dominantColors pixels', {
                    work: (raster) => Result.getOrThrow(dominantColors(raster, { count: CLUSTERS.length })).map(({ color }) => color.toHex()),
                    verify: (hexes) => {
                        assert.strictEqual(hexes.length, CLUSTERS.length);
                        assert.isTrue(Array.zipWith(hexes, CLUSTERS, (hex, { center }) => Array.zipWith(Uint8Array.fromHex(hex.slice(1)), center, (actual, expected) => Math.abs(actual - expected) <= 2).every(Boolean)).every(Boolean));
                    },
                }),
            ],
        );
    });

    it('pigment recipes of measured spectra', async ({ bench, random }) => {
        const pigments = Array.map(
            [
                [0.95, 0.95, 0.94],
                [0.95, 0.78, 0.08],
                [0.08, 0.28, 0.76],
            ] as const,
            (rgb) => Pigment.fromColor(Color.of(spaces.sRGB, rgb)),
        );
        await Workload.measure(
            bench,
            [20, 200].map(
                (count) =>
                    [
                        count,
                        Array.makeBy(count, () => {
                            const weights = Array.map(pigments, () => random.float(0.05, 1.05));
                            return { spectrum: Pigment.mix(Schema.decodeSync(Pigment.Mixture)(Array.zip(pigments, weights))).reflectance(), concentrations: weights.map((weight) => weight / Number.sumAll(weights)) };
                        }),
                    ] as const,
            ),
            (workload) => [
                workload('Pigment.recipe spectra', {
                    work: (mixtures) => mixtures.map(({ spectrum }) => Result.getOrThrow(Pigment.recipe(spectrum, pigments)).concentrations),
                    verify: (recipes, mixtures) => {
                        assert.strictEqual(recipes.length, mixtures.length);
                        assert.isTrue(Array.zipWith(recipes, mixtures, (recipe, { concentrations }) => recipe.length === concentrations.length && Array.zipWith(recipe, concentrations, (actual, expected) => Math.abs(actual - expected) < 1e-4).every(Boolean)).every(Boolean));
                    },
                }),
            ],
        );
    });

    it('accessible schemes and translucent surfaces', async ({ bench }) => {
        const rgb = (color: Color) => coordinates(color.to(spaces.sRGB)).map((channel) => Color.clampUnit(channel));
        await Workload.measure(
            bench,
            [1, 4].map((count) => {
                const options = Array.makeBy(count, (index) => ({ tones: { accent: `oklch(0.61 0.17 ${(175 + index * 30) % 360})` }, variant: { _tag: 'Tonal', source: `oklch(0.64 0.16 ${25 + index * 30})` } }) as const);
                return [count, { options, schemes: options.map((option) => Result.getOrThrow(ColorScheme.derive(option))) }] as const;
            }),
            (workload) => [
                workload('ColorScheme.derive schemes', {
                    work: ({ options }) => options.map((option) => Result.getOrThrow(ColorScheme.derive(option))),
                    verify: (schemes, { options }) => {
                        assert.strictEqual(schemes.length, options.length);
                        assert.isTrue(Array.cartesian(schemes, ['light', 'dark'] as const).every(([{ colors }, mode]) => contrast(rgb(colors['neutral-text'][mode]), rgb(colors.canvas[mode])) >= 6.99 && [colors.muted, colors['accent-text']].every((ink) => contrast(rgb(ink[mode]), rgb(colors.canvas[mode])) >= 4.49)));
                    },
                    digest: (schemes) => schemes.map(({ colors }) => Record.map(Struct.pick(colors, ['canvas', 'neutral-text', 'accent-text', 'muted']), ({ light, dark }) => [light.toHex(), dark.toHex()])),
                }),
                workload('material schemes', {
                    work: ({ schemes }) => schemes.map((scheme) => Result.getOrThrow(material(scheme, { backdrops: [Color.black, Color.white] }))),
                    verify: (solved, { schemes }) => {
                        assert.isTrue(
                            Array.cartesian(Array.zip(solved, schemes), ['light', 'dark'] as const).every(([[{ fills }, { colors }], mode]) => {
                                const surfaces = Array.cartesian(fills, [0, 1]).map(([{ [mode]: fill }, level]) => rgb(fill).map((channel) => level + (channel - level) * (fill.alpha ?? 1)));
                                return Array.cartesian([colors['neutral-text'], colors.muted, colors['accent-text']], surfaces).every(([{ [mode]: ink }, surface]) => contrast(rgb(ink), surface) >= 4.49);
                            }),
                        );
                    },
                    digest: (solved) => solved.map(({ fills, hairline, specular }) => [...fills, hairline, specular].map(({ light, dark }) => [light.alpha, dark.alpha])),
                }),
            ],
        );
    });
});
