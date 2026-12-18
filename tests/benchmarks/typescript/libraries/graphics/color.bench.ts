import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Workload } from '@rasm/bench/workload';
import { Color } from '@rasm/color/color';
import { GamutBoundary } from '@rasm/color/icc/gamut-boundary';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Lut } from '@rasm/color/image/lut';
import { Raster } from '@rasm/color/image/raster';
import { Pigment } from '@rasm/color/spectral/pigment';
import { Material } from '@rasm/color/theme/material';
import { Palette } from '@rasm/color/theme/palette';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { spaces } from 'colorjs.io/fn';
import { Array, identity, Number, Record, Result, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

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
const LITTLECMS_PROOFS = [
    { rgb: [0, 0, 0], proof: [212, 183, 115, 255, 27, 26, 27] },
    { rgb: [255, 255, 255], proof: [0, 0, 0, 0, 255, 255, 255] },
    { rgb: [255, 0, 0], proof: [0, 235, 255, 0, 212, 70, 51] },
    { rgb: [0, 255, 0], proof: [176, 0, 255, 0, 113, 174, 76] },
    { rgb: [0, 0, 255], proof: [240, 220, 0, 0, 60, 65, 140] },
    { rgb: [128, 128, 128], proof: [131, 107, 106, 45, 128, 128, 128] },
    { rgb: [26, 179, 77], proof: [218, 0, 250, 0, 63, 160, 80] },
    { rgb: [51, 153, 204], proof: [205, 36, 9, 22, 52, 152, 200] },
];
const CLUSTERS = [
    { center: [200, 40, 40], share: 5 },
    { center: [40, 160, 60], share: 4 },
    { center: [40, 60, 190], share: 3 },
    { center: [220, 200, 60], share: 2 },
    { center: [120, 120, 120], share: 1 },
];
const ASE_KINDS = ['global', 'spot', 'process'] as const;
const ASE_MODELS = [
    { tag: [0x52_47, 0x42_20], channels: 3, value: ([r = 0, g = 0, b = 0]: readonly number[]) => ({ _tag: 'Color', color: Color.of(spaces.sRGB, [r, g, b]) }) as const },
    { tag: [0x43_4d, 0x59_4b], channels: 4, value: ([c = 0, m = 0, y = 0, k = 0]: readonly number[]) => ({ _tag: 'Cmyk', c, m, y, k }) as const },
    { tag: [0x4c_41, 0x42_20], channels: 3, value: ([l = 0, a = 0, b = 0]: readonly number[]) => ({ _tag: 'Color', color: Color.of(spaces.Lab, [l * 100, a, b]) }) as const },
];
const FLOAT32_HIGH_WORDS = [
    { value: 0, word: 0 },
    { value: 0.25, word: 0x3e_80 },
    { value: 0.5, word: 0x3f_00 },
    { value: 0.75, word: 0x3f_40 },
    { value: 1, word: 0x3f_80 },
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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color', () => {
    it('raster channel order and color conversion', { timeout: 900_000 }, async ({ bench, random }) => {
        const lut = affineLut(33);
        using transform = Result.getOrThrow(Result.all([IccProfile.builtin('*sRGB'), IccProfile.decode(readFileSync(join(import.meta.dirname, 'fixtures', 'DisplayP3-v4.icc')))]).pipe(Result.flatMap((profiles) => IccTransform.of(profiles, { buildLut: true }))));
        await Workload.measure(
            bench,
            [65_536, 1_048_576].map((pixels) => [pixels, Raster.make({ width: Math.sqrt(pixels), height: Math.sqrt(pixels), space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: random.fork(`raster ${pixels}`).bytes(pixels * 4) })] as const),
            (workload) => [
                workload('raster.reorder pixels', {
                    work: (raster) => raster.reorder(['b', 'g', 'r', 'a']),
                    verify: ({ channels, data }, raster) => {
                        assert.deepStrictEqual(channels.order, ['b', 'g', 'r', 'a']);
                        assert.strictEqual(data.length, raster.data.length);
                        assert.isTrue(data.every((channel, index) => channel === raster.data[index % 4 === 3 ? index : index - 2 * (index % 4) + 2]));
                    },
                    digest: Struct.get('data'),
                    cost: identity,
                }),
                workload('raster.to pixels', { work: (raster) => raster.to(spaces.P3), verify: (output, raster) => assertPixels(output, raster, { expected: displayP3, tolerance: 1 }), digest: Struct.get('data'), cost: identity }),
                workload('lut.apply pixels', { work: (raster) => lut.apply(raster), verify: (output, raster) => assertPixels(output, raster, { expected: graded, tolerance: 1 }), digest: Struct.get('data'), cost: identity }),
                workload('transform.convertBuffer pixels', {
                    work: (raster) => Result.getOrThrow(transform.convertBuffer(raster)),
                    verify: (output, raster) => {
                        assert.instanceOf(output, Raster);
                        assertPixels(output, raster, { expected: displayP3, tolerance: 3 });
                    },
                    digest: Struct.get('data'),
                    cost: identity,
                }),
            ],
        );
    });

    it('3D LUT sampling', async ({ bench, random }) => {
        const probes = Array.makeBy(32, () => [random.float(), random.float(), random.float()] as const);
        await Workload.measure(
            bench,
            [17, 65].map((side) => [side ** 3, side] as const),
            (workload) => [
                workload('Lut.of nodes', {
                    work: affineLut,
                    verify: (lut, side) => {
                        assert.strictEqual(lut.lattice.data.length, 3 * side ** 3);
                        assert.isTrue(probes.every((rgb) => Array.zipWith(coordinates(lut.apply(Color.of(spaces.sRGB, rgb))), graded(rgb), (actual, expected) => Math.abs(actual - expected) < 1e-9).every(Boolean)));
                    },
                    digest: ({ lattice }) => lattice.data,
                    cost: identity,
                }),
            ],
        );
    });

    it('gamut boundary of a display profile', { timeout: 900_000 }, async ({ bench }) => {
        const profile = Result.getOrThrow(IccProfile.builtin('*sRGB'));
        await Workload.measure(
            bench,
            [33, 101].map((side) => [side ** 3 - (side - 2) ** 3, GamutBoundary.Resolution.make(side)] as const),
            (workload) => [
                workload('profile.gamut surface colors', { work: (resolution) => Result.getOrThrow(profile.gamut({ resolution })), verify: (boundary) => assert.closeTo(boundary.volume(), CIELAB_VOLUME_OF_SRGB, CIELAB_VOLUME_OF_SRGB / 10), digest: ({ hues }) => hues.map(Struct.get('boundary')), cost: identity }),
            ],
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
                workload('Palette.fromPixels pixels', {
                    work: (raster) => Result.getOrThrow(Palette.fromPixels(raster, { count: CLUSTERS.length })).palette.swatches.map(Struct.get('name')),
                    verify: (hexes) => {
                        assert.strictEqual(hexes.length, CLUSTERS.length);
                        assert.isTrue(Array.zipWith(hexes, CLUSTERS, (hex, { center }) => Array.zipWith(Uint8Array.fromHex(hex.slice(1)), center, (actual, expected) => Math.abs(actual - expected) <= 2).every(Boolean)).every(Boolean));
                    },
                    cost: identity,
                }),
            ],
        );
    });

    it('print profile decode and proof', async ({ bench, random }) => {
        const { display, press } = Record.map({ display: 'DisplayP3-v4.icc', press: 'FOGRA39L_coated.icc' }, (file) => readFileSync(join(import.meta.dirname, 'fixtures', file)));
        const profiles = Result.getOrThrow(Result.all([IccProfile.decode(display), IccProfile.decode(press)]));
        using separation = Result.getOrThrow(IccTransform.of(profiles));
        using proofing = Result.getOrThrow(IccTransform.of([profiles[1], profiles[0]]));
        await Workload.measure(bench, [[press.byteLength, press]], (workload) => [
            workload('IccProfile.decode bytes', { work: (bytes) => Result.getOrThrow(IccProfile.decode(bytes)), verify: ({ version, header }) => assert.deepStrictEqual([version.major, header.profileClass, header.dataSpace, header.pcs], [2, 'prtr', 'CMYK', 'LAB']), digest: Struct.get('header') }),
        ]);
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => [count, [...LITTLECMS_PROOFS.map(({ rgb }) => rgb.map((channel) => channel / 255)), ...Array.makeBy(count - LITTLECMS_PROOFS.length, () => [random.float(), random.float(), random.float()])]] as const),
            (workload) => [
                workload('transform.convertChannels colors', {
                    work: (colors) =>
                        colors.map((rgb) => {
                            const inks = Result.getOrThrow(separation.convertChannels(rgb));
                            return [...inks, ...Result.getOrThrow(proofing.convertChannels(inks))];
                        }),
                    verify: (proofs, colors) => {
                        assert.strictEqual(proofs.length, colors.length);
                        assert.isTrue(Array.zipWith(proofs, LITTLECMS_PROOFS, (channels, { proof }) => channels.length === proof.length && Array.zipWith(channels, proof, (channel, expected) => Math.abs(channel * 255 - expected) <= 3).every(Boolean)).every(Boolean));
                    },
                    cost: identity,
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
                    cost: identity,
                }),
            ],
        );
    });

    it('accessible schemes and translucent surfaces', async ({ bench }) => {
        const backdrops = [0, 1] as const;
        const rgb = (color: Color) => coordinates(color.to(spaces.sRGB)).map((channel) => Color.clampUnit(channel));
        await Workload.measure(
            bench,
            [1, 12].map((count) => {
                const options = Array.makeBy(count, (index) => ({ seeds: { accent: `oklch(0.64 0.16 ${25 + index * 30})` }, variant: { _tag: 'Tonal', accent: `oklch(0.61 0.17 ${(175 + index * 30) % 360})` } }) as const);
                return [count, { options, schemes: options.map((option) => Result.getOrThrow(ColorScheme.derive(option))) }] as const;
            }),
            (workload) => [
                workload('ColorScheme.derive schemes', {
                    work: ({ options }) => options.map((option) => Result.getOrThrow(ColorScheme.derive(option))),
                    verify: (schemes, { options }) => {
                        assert.strictEqual(schemes.length, options.length);
                        assert.isTrue(schemes.flatMap(({ light, dark }) => [light, dark]).every(({ canvas, foreground, muted, accent }) => contrast(rgb(foreground), rgb(canvas)) >= 6.99 && [muted, accent].every((ink) => contrast(rgb(ink), rgb(canvas)) >= 4.49)));
                    },
                    digest: (schemes) => schemes.map((scheme) => Record.map(Struct.pick(scheme, ['light', 'dark']), ({ canvas, foreground, accent, muted }) => [canvas, foreground, accent, muted].map((color) => color.toHex()))),
                    cost: identity,
                }),
                workload('Material.glass schemes', {
                    work: ({ schemes }) => schemes.map((scheme) => Result.getOrThrow(Material.glass({ scheme, backdrops: Array.map(backdrops, (level) => Color.of(spaces.sRGB, [level, level, level])) }))),
                    verify: (solved, { schemes }) => {
                        assert.strictEqual(solved.length, schemes.length);
                        assert.isTrue(
                            solved
                                .flatMap(({ light, dark }) => [light, dark])
                                .every(({ start, end, ink, inkMuted, ring }) => {
                                    const surfaces = Array.cartesian([start, end], backdrops).map(([stop, level]) => rgb(stop).map((channel) => level + (channel - level) * (stop.alpha ?? 1)));
                                    return Array.cartesian([ink, inkMuted, ring], surfaces).every(([color, surface]) => contrast(rgb(color), surface) >= 4.49);
                                }),
                        );
                    },
                    digest: (solved) => solved.map(({ light, dark }) => [light, dark].map(({ start, hairline, specular }) => [start, hairline, specular].map(Struct.get('alpha')))),
                    cost: identity,
                }),
            ],
        );
    });

    it('Adobe swatch exchange files', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [10, 1000].map((count) => {
                const draw = random.fork(`swatches ${count}`);
                const long = (value: number) => [value >>> 16, value & 0xff_ff];
                const named = (name: string) => [name.length + 1, ...Array.fromIterable(name).map((character) => character.charCodeAt(0)), 0];
                const block = (type: number, body: readonly number[]) => [type, ...long(2 * body.length), ...body];
                const groups = Array.chunksOf(
                    Array.makeBy(count, (index) => {
                        const name = `Swatch ${index}`;
                        const kind = Math.floor(index / ASE_MODELS.length) % ASE_KINDS.length;
                        const { tag, channels, value } = Array.getUnsafe(ASE_MODELS, index % ASE_MODELS.length);
                        const drawn = Array.makeBy(channels, () => draw.pick(FLOAT32_HIGH_WORDS));
                        return { swatch: Palette.Swatch.make({ name, kind: Array.getUnsafe(ASE_KINDS, kind), value: value(drawn.map(Struct.get('value'))) }), words: block(0x00_01, [...named(name), ...tag, ...drawn.flatMap(({ word }) => [word, 0]), kind]) };
                    }),
                    10,
                ).map((entries, index) => ({ name: `Group ${index}`, entries }));
                const words = [0x41_53, 0x45_46, 1, 0, ...long(count + 2 * groups.length), ...groups.flatMap(({ name, entries }) => [...block(0xc0_01, named(name)), ...entries.flatMap(Struct.get('words')), ...block(0xc0_02, [])])];
                return [count, { palette: Palette.make({ groups: groups.map(({ name, entries }) => Palette.Group.make({ name, swatches: entries.map(Struct.get('swatch')) })) }), bytes: Uint8Array.from(words.flatMap((word) => [word >>> 8, word & 0xff])) }] as const;
            }),
            (workload) => [
                workload('palette.toAse swatches', { work: ({ palette }) => Result.getOrThrow(palette.toAse()), verify: (output, { bytes }) => assert.deepStrictEqual(output, bytes), cost: identity }),
                workload('Palette.fromAse swatches', { work: ({ bytes }) => Result.getOrThrow(Palette.fromAse(bytes)), verify: ({ groups }, { palette }) => assert.deepStrictEqual(groups, palette.groups), digest: ({ allSwatches }) => allSwatches.map(Struct.pick(['name', 'kind'])), cost: identity }),
            ],
        );
    });
});
