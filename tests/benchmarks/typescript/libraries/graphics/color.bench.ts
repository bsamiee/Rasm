import { readFileSync } from 'node:fs';
import { join } from 'node:path';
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
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { type PlainColorObject, spaces, to } from 'colorjs.io/fn';
import { Array, Match, Number, Option, Record, Result, Schema, Struct } from 'effect';
import { assert, describe, it, type RandomSource } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = { pixels: Array.make(256, 2048), lattice: Array.make(17, 65), surface: Array.make(9, 33), colors: Array.make(1000, 10_000), spectra: Array.make(20, 200), schemes: Array.make(1, 12), swatches: Array.make(10, 1000) };
const PERMUTATION = [2, 1, 0, 3];
const RESOLUTION = Schema.decodeSync(GamutBoundary.Resolution)(72);
const BACKDROPS = Array.make(Color.of(spaces.sRGB, [0, 0, 0]), Color.of(spaces.sRGB, [1, 1, 1]));
const KINDS = ['global', 'spot', 'process'] as const;
const ICC_PROBES = [
    { rgb: [0, 0, 0], proof: [212, 183, 115, 255, 27, 26, 27] },
    { rgb: [255, 255, 255], proof: [0, 0, 0, 0, 255, 255, 255] },
    { rgb: [255, 0, 0], proof: [0, 235, 255, 0, 212, 70, 51] },
    { rgb: [0, 255, 0], proof: [176, 0, 255, 0, 113, 174, 76] },
    { rgb: [0, 0, 255], proof: [240, 220, 0, 0, 60, 65, 140] },
    { rgb: [128, 128, 128], proof: [131, 107, 106, 45, 128, 128, 128] },
    { rgb: [26, 179, 77], proof: [218, 0, 250, 0, 63, 160, 80] },
    { rgb: [51, 153, 204], proof: [205, 36, 9, 22, 52, 152, 200] },
];
const CODECS = {
    Ase: { encode: (palette: Palette) => palette.toAse(), decode: Palette.fromAse, tolerance: 1e-6, kept: true },
    Aco: { encode: (palette: Palette) => palette.toAco(), decode: Palette.fromAco, tolerance: 1e-4, kept: false },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const raster = (random: RandomSource, side: number) => Raster.make({ width: side, height: side, space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: random.fork(`raster ${side}`).bytes(side * side * 4) });

const gradeP3 = (color: Color) => {
    const [l = 0, c = 0, h = 0] = color.to(spaces.OKLCH).coords.map((coord) => coord ?? 0);
    return Color.of(spaces.OKLCH, [Number.clamp(l * 1.04, { minimum: 0, maximum: 1 }), c * 0.95, h]).to(spaces.P3);
};

const proofProbe = (index: number) => (index % 127 === 0 ? Array.get(ICC_PROBES, Math.floor(index / 127) % ICC_PROBES.length) : Option.none());

const assertAlpha = (source: Raster, output: Raster) => {
    assert.deepStrictEqual([output.width, output.height, output.data.length], [source.width, source.height, source.data.length]);
    assert.isTrue(output.data.every((channel, index) => index % 4 !== 3 || channel === source.data[index]));
};

const assertMap = (source: Raster, output: Raster, { transform, tolerance }: { readonly transform: (color: Color) => Color; readonly tolerance: number }) => {
    assertAlpha(source, output);
    assert.strictEqual(output.space, spaces.P3);
    assert.isTrue(
        Array.makeBy(257, (slot) => 4 * Math.floor((slot * (source.width * source.height - 1)) / 256)).every((base) => {
            const [r = 0, g = 0, b = 0] = Array.fromIterable(source.data.subarray(base, base + 3)).map((sample) => sample / 255);
            const expected = transform(Color.of(source.space, [r, g, b])).coords.map((sample) => Math.round(255 * Number.clamp(sample ?? 0, { minimum: 0, maximum: 1 })));
            return expected.every((channel, offset) => Math.abs(channel - (output.data[base + offset] ?? -255)) <= tolerance);
        }),
    );
};

const alphaOf = (color: Color): number => color.alpha ?? 1;

const swatchChannels = ({ value }: Palette['swatches'][number]) =>
    Match.valueTags(value, {
        Color: ({ color }) => color.coords.map((coord) => coord ?? 0),
        Cmyk: ({ c, m, y, k }) => [c, m, y, k],
        Gray: ({ gray }) => [gray],
    });

const assertPalette = (decoded: Palette, source: Palette, { tolerance, kept }: (typeof CODECS)[keyof typeof CODECS]) => {
    const read = decoded.allSwatches;
    const written = source.allSwatches;
    assert.deepStrictEqual(
        read.map(({ name, kind, value }) => [name, kind, value._tag]),
        written.map(({ name, kind, value }) => [name, kept ? kind : 'process', value._tag]),
    );
    assert.deepStrictEqual(
        decoded.groups.map(({ name, swatches }) => [name, swatches.length]),
        kept ? source.groups.map(({ name, swatches }) => [name, swatches.length]) : [],
    );
    assert.isTrue(Array.zipWith(read, written, (left, right) => Array.zipWith(swatchChannels(left), swatchChannels(right), (a, b) => Math.abs(a - b) <= tolerance).every(Boolean)).every(Boolean));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color', () => {
    it('raster channel reorder', async ({ bench, random }) => {
        const rows = Array.map(SIZES.pixels, (side) => {
            const input = raster(random, side);
            return [
                BenchmarkCase.sync(bench, `raster.reorder ${side}² pixels`, {
                    work: () => input.reorder(['b', 'g', 'r', 'a']),
                    validate: (output) => {
                        assertAlpha(input, output);
                        assert.strictEqual(output.channels.order.join(''), 'bgra');
                        assert.isTrue(output.data.every((channel, index) => channel === input.data[index - (index % 4) + Array.getUnsafe(PERMUTATION, index % 4)]));
                    },
                    fingerprint: Struct.get('data'),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('raster color space conversion', { timeout: 900_000 }, async ({ bench, random }) => {
        const rows = Array.map(SIZES.pixels, (side) => {
            const input = raster(random, side);
            return [
                BenchmarkCase.sync(bench, `raster.map ${side}² pixels`, {
                    work: () => input.map(spaces.P3, (plain) => to(plain, spaces.P3)),
                    validate: (output) => assertMap(input, output, { transform: (color) => color.to(spaces.P3), tolerance: 1 }),
                    fingerprint: Struct.get('data'),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('3D LUT application', { timeout: 900_000 }, async ({ bench, random }) => {
        const lut = Result.getOrThrow(Lut.of(gradeP3, { input: spaces.sRGB, output: spaces.P3, size: 33 }));
        const rows = Array.map(SIZES.pixels, (side) => {
            const input = raster(random, side);
            return [
                BenchmarkCase.sync(bench, `lut.apply ${side}² pixels`, {
                    work: () => lut.apply(input),
                    validate: (output) => assertMap(input, output, { transform: gradeP3, tolerance: 3 }),
                    fingerprint: Struct.get('data'),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('3D LUT synthesis', async ({ bench, random }) => {
        const probes = Array.makeBy(32, () => Color.of(spaces.sRGB, [random.float(), random.float(), random.float()]));
        const rows = Array.map(SIZES.lattice, (size) => [
            BenchmarkCase.sync(bench, `Lut.of ${size}³ lattice`, {
                work: () => Result.getOrThrow(Lut.of(gradeP3, { input: spaces.sRGB, output: spaces.P3, size })),
                validate: (lut) => {
                    assert.strictEqual(lut.lattice.data.length, size ** 3 * 3);
                    assert.isTrue(lut.lattice.data.every(globalThis.Number.isFinite));
                    assert.isBelow(lut.deviation.max, 0.03);
                    assert.isTrue(probes.every((color) => lut.apply(color).deltaE(gradeP3(color), 'OK') < 0.03));
                },
                fingerprint: (lut) => lut.lattice.data,
            }),
        ]);
        await Oracle.scale(bench, rows);
    });

    it('gamut boundary surface', async ({ bench, random }) => {
        const queries = Array.makeBy(10_000, () => ({ lightness: random.float(), hue: random.float(0, 360) }));
        const rows = Array.map(SIZES.surface, (size) => {
            const levels = Array.makeBy(size, (index) => index / (size - 1));
            const points = Array.prepend(
                Array.flatMap(levels, (r) => Array.flatMap(levels, (g): PlainColorObject[] => levels.flatMap((b) => (r === 0 || r === 1 || g === 0 || g === 1 || b === 0 || b === 1 ? [{ space: spaces.sRGB, coords: [r, g, b], alpha: 1 }] : [])))),
                Color.of(spaces.sRGB, [0, 0, 0]).toPlain(),
            );
            return [
                BenchmarkCase.sync(bench, `GamutBoundary.fromSurface ${size}³ lattice`, {
                    work: () => GamutBoundary.fromSurface(points, RESOLUTION),
                    validate: (gamut) => {
                        const chroma = queries.map(({ lightness, hue }) => gamut.maxChroma(lightness, hue));
                        assert.strictEqual(gamut.hues.length, RESOLUTION);
                        assert.isAbove(gamut.volume(), 0);
                        assert.deepStrictEqual([gamut.maxChroma(0, 0), gamut.maxChroma(1, 0)], [0, 0]);
                        assert.isAbove(gamut.maxChroma(0.5, 30), 0);
                        assert.isAbove(Number.sumAll(chroma), queries.length * 0.05);
                        assert.isTrue(
                            Array.zipWith(chroma, queries, (value, { lightness, hue }) => {
                                const position = (hue / 360) * gamut.hues.length;
                                const lower = Math.floor(position);
                                const at = (index: number) =>
                                    Option.match(
                                        Array.findFirst(Array.window(Array.getUnsafe(gamut.hues, index % gamut.hues.length).boundary, 2), ([[low], [high]]) => Number.between(lightness, { minimum: low, maximum: high })),
                                        {
                                            onNone: () => 0,
                                            onSome: ([[low, a], [high, b]]) => (high === low ? a : a + ((lightness - low) / (high - low)) * (b - a)),
                                        },
                                    );
                                return value >= 0 && Math.abs(value - (at(lower) * (1 - position + lower) + at(lower + 1) * (position - lower))) < 1e-8;
                            }).every(Boolean),
                        );
                    },
                    fingerprint: (gamut) => gamut.hues.map(Struct.get('boundary')),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('ICC profile decode, buffer conversion, and print proof', { timeout: 900_000 }, async ({ bench, random }) => {
        const profiles = Array.map(Array.make({ file: 'DisplayP3-v4.icc', header: [4, 'mntr', 'RGB', 'XYZ'] }, { file: 'FOGRA39L_coated.icc', header: [2, 'prtr', 'CMYK', 'LAB'] }), ({ file, header }) => ({ header, bytes: readFileSync(join(import.meta.dirname, 'fixtures', file)) }));
        const p3 = Result.getOrThrow(IccProfile.decode(Array.headNonEmpty(profiles).bytes));
        const cmyk = Result.getOrThrow(IccProfile.decode(Array.lastNonEmpty(profiles).bytes));
        using srgbToP3 = Result.getOrThrow(IccTransform.of([Result.getOrThrow(IccProfile.builtin('*sRGB')), p3], { buildLut: true }));
        using press = Result.getOrThrow(IccTransform.of([p3, cmyk]));
        using display = Result.getOrThrow(IccTransform.of([cmyk, p3]));
        assert.deepStrictEqual([press.inputChannels, press.outputChannels, display.inputChannels, display.outputChannels], [3, 4, 4, 3]);
        assert.isAbove(press.convertChannels([0, 0, 0]).pipe(Result.getOrThrow, Number.sumAll), press.convertChannels([1, 1, 1]).pipe(Result.getOrThrow, Number.sumAll) + 0.5);
        const swatches = Array.makeBy(Array.lastNonEmpty(SIZES.colors), (index) =>
            Option.match(proofProbe(index), {
                onNone: () => [random.float(), random.float(), random.float()],
                onSome: ({ rgb }) => rgb.map((channel) => channel / 255),
            }),
        );
        const decodeRows = Array.map(profiles, ({ header, bytes }) => [
            BenchmarkCase.sync(bench, `IccProfile.decode ${bytes.byteLength} bytes`, {
                work: () => Result.getOrThrow(IccProfile.decode(bytes)),
                validate: (profile) => assert.deepStrictEqual([profile.version.major, profile.header.profileClass, profile.header.dataSpace, profile.header.pcs], header),
                fingerprint: (profile) => [profile.version.major, profile.header.dataSpace, profile.header.pcs, profile.header.profileClass],
            }),
        ]);
        const bufferRows = Array.map(SIZES.pixels, (side) => {
            const input = raster(random, side);
            return [
                BenchmarkCase.sync(bench, `transform.convertBuffer ${side}² pixels`, {
                    work: () => Result.getOrThrow(srgbToP3.convertBuffer(input)),
                    validate: (output) => {
                        assert.instanceOf(output, Raster);
                        assertMap(input, output, { transform: (color) => color.to(spaces.P3), tolerance: 3 });
                    },
                    fingerprint: Struct.get('data'),
                }),
            ];
        });
        const proofRows = Array.map(SIZES.colors, (count) => {
            const colors = swatches.slice(0, count);
            return [
                BenchmarkCase.sync(bench, `transform.convertChannels ${count} colors`, {
                    work: () =>
                        colors.map((rgb) => {
                            const ink = Result.getOrThrow(press.convertChannels(rgb));
                            return [...ink, ...Result.getOrThrow(display.convertChannels(ink))];
                        }),
                    validate: (proofs) => {
                        assert.strictEqual(proofs.length, count);
                        assert.isTrue(proofs.every((channels) => channels.length === 7 && channels.every((channel) => Number.between(channel, { minimum: 0, maximum: 1 }))));
                        assert.isTrue(
                            proofs.every((channels, index) =>
                                Option.match(proofProbe(index), {
                                    onNone: () => true,
                                    onSome: ({ proof }) => channels.every((value, offset) => Math.abs(value * 255 - Array.getUnsafe(proof, offset)) <= 3),
                                }),
                            ),
                        );
                    },
                }),
            ];
        });
        await Oracle.scale(bench, decodeRows);
        await Oracle.scale(bench, bufferRows);
        await Oracle.scale(bench, proofRows);
    });

    it('spectral pigment recipes', async ({ bench, random }) => {
        const pigments = Array.make(Pigment.fromColor(Color.of(spaces.sRGB, [0.95, 0.95, 0.94])), Pigment.fromColor(Color.of(spaces.sRGB, [0.95, 0.78, 0.08])), Pigment.fromColor(Color.of(spaces.sRGB, [0.08, 0.28, 0.76])));
        const targets = Array.makeBy(Array.lastNonEmpty(SIZES.spectra), () => {
            const weights = Array.map(pigments, () => random.float(0.05, 1.05));
            return { spectrum: Pigment.mix(Schema.decodeSync(Pigment.Mixture)(Array.zip(pigments, weights))).reflectance(), concentrations: weights.map((weight) => weight / Number.sumAll(weights)) };
        });
        const rows = Array.map(SIZES.spectra, (count) => {
            const measured = targets.slice(0, count);
            return [
                BenchmarkCase.sync(bench, `Pigment.recipe ${count} spectra`, {
                    work: () => measured.map(({ spectrum }) => Result.getOrThrow(Pigment.recipe(spectrum, pigments))),
                    validate: (recipes) => {
                        assert.strictEqual(recipes.length, count);
                        assert.isTrue(
                            Array.zipWith(
                                recipes,
                                measured,
                                ({ concentrations, distance, color }, target) =>
                                    concentrations.length === pigments.length &&
                                    Math.abs(Number.sumAll(concentrations) - 1) < 1e-6 &&
                                    concentrations.every(Number.isGreaterThanOrEqualTo(0)) &&
                                    Array.zipWith(concentrations, target.concentrations, (weight, targetWeight) => Math.abs(weight - targetWeight)).every(Number.isLessThan(1e-4)) &&
                                    distance < 1e-4 &&
                                    color.deltaE(target.spectrum.color()) < 1e-4,
                            ).every(Boolean),
                        );
                    },
                    fingerprint: (recipes) => recipes.map(Struct.get('concentrations')),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('scheme derivation and glass contrast solver', async ({ bench }) => {
        const seeds = Array.makeBy(Array.lastNonEmpty(SIZES.schemes), (index) => ({ seeds: { accent: `oklch(0.64 0.16 ${25 + index * 30})` }, variant: { _tag: 'Tonal' as const, accent: `oklch(0.61 0.17 ${(175 + index * 30) % 360})` } }));
        const rows = Array.map(SIZES.schemes, (count) => {
            const options = seeds.slice(0, count);
            const schemes = options.map((held) => Result.getOrThrow(ColorScheme.derive(held)));
            return [
                BenchmarkCase.sync(bench, `ColorScheme.derive ${count} schemes`, {
                    work: () => options.map((held) => Result.getOrThrow(ColorScheme.derive(held))),
                    validate: (derived) => {
                        assert.strictEqual(derived.length, count);
                        assert.isTrue(derived.every((scheme) => Array.isReadonlyArrayEmpty(scheme.verify())));
                    },
                    fingerprint: (derived) => derived.map((scheme) => Record.map(Struct.pick(scheme, ['light', 'dark']), ({ canvas, foreground, accent, muted }) => [canvas, foreground, accent, muted].map((color) => color.toHex()))),
                }),
                BenchmarkCase.sync(bench, `Material.glass ${count} schemes`, {
                    work: () => schemes.map((scheme) => Result.getOrThrow(Material.glass({ scheme, backdrops: BACKDROPS }))),
                    validate: (solved) => {
                        assert.strictEqual(solved.length, count);
                        assert.isTrue(
                            Array.zipWith(schemes, solved, (scheme, glass) =>
                                Array.make('light' as const, 'dark' as const).every((mode) => {
                                    const { start, end, hairline, specular, ink, inkMuted, ring } = glass[mode];
                                    const view = scheme.viewing[mode].view();
                                    const surfaces = Array.flatMap(Array.make(start, end), (stop) => Array.map(BACKDROPS, (backdrop) => stop.compositeOver(backdrop)));
                                    return (
                                        alphaOf(start) > 0 &&
                                        alphaOf(start) <= 1 &&
                                        alphaOf(end) === alphaOf(start) &&
                                        Number.between(alphaOf(hairline), { minimum: 0, maximum: 1 }) &&
                                        Number.between(alphaOf(specular), { minimum: 0, maximum: 1 }) &&
                                        Array.make(ink, inkMuted, ring).every((held) => held.meetsMinimum(surfaces, Option.getOrThrow(scheme.level('muted')), view))
                                    );
                                }),
                            ).every(Boolean),
                        );
                    },
                    fingerprint: (solved) => solved.map(({ light, dark }) => [alphaOf(light.start), alphaOf(dark.start), alphaOf(light.hairline), alphaOf(dark.hairline)]),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('ASE and ACO swatch codecs', async ({ bench, random }) => {
        const rows = Array.map(SIZES.swatches, (count) => {
            const draw = random.fork(`palette ${count}`);
            const values = [() => ({ _tag: 'Color' as const, color: Color.of(spaces.sRGB, [draw.float(), draw.float(), draw.float()]) }), () => ({ _tag: 'Cmyk' as const, c: draw.float(), m: draw.float(), y: draw.float(), k: draw.float() }), () => ({ _tag: 'Gray' as const, gray: draw.float() })] as const;
            const source = Palette.make({
                name: `Palette ${count}`,
                groups: Array.chunksOf(
                    Array.makeBy(count, (index) => Palette.Swatch.make({ name: `Swatch ${index}`, kind: Array.getUnsafe(KINDS, index % KINDS.length), value: Array.getUnsafe(values, index % values.length)() })),
                    10,
                ).map((swatches, group) => Palette.Group.make({ name: `Group ${group}`, swatches })),
            });
            return Record.toEntries(CODECS).flatMap(([format, codec]) => {
                const bytes = Result.getOrThrow(codec.encode(source));
                return [
                    BenchmarkCase.sync(bench, `palette.to${format} ${count} swatches`, {
                        work: () => Result.getOrThrow(codec.encode(source)),
                        validate: (encoded) => assertPalette(Result.getOrThrow(codec.decode(encoded)), source, codec),
                    }),
                    BenchmarkCase.sync(bench, `Palette.from${format} ${count} swatches`, {
                        work: () => Result.getOrThrow(codec.decode(bytes)),
                        validate: (decoded) => assertPalette(decoded, source, codec),
                        fingerprint: (decoded) => decoded.allSwatches.map((swatch) => [swatch.name, swatch.kind, swatchChannels(swatch)]),
                    }),
                ];
            });
        });
        await Oracle.scale(bench, rows);
    });
});
