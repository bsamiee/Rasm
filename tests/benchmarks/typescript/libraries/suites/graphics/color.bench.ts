import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Color } from '@rasm/color/color';
import { GamutBoundary } from '@rasm/color/icc/gamut-boundary';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Lut } from '@rasm/color/image/lut';
import { Raster } from '@rasm/color/image/raster';
import { Pigment } from '@rasm/color/spectral/pigment';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { type PlainColorObject, spaces, to } from 'colorjs.io/fn';
import { Array, Effect, FileSystem, Number, Option, Result, Schema, Struct } from 'effect';
import { assert, describe, it, type RandomSource } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RASTER_SIZES = Array.make({ width: 256, height: 256 }, { width: 1024, height: 1024 }, { width: 2560, height: 1440 });
const PERMUTATION = [2, 1, 0, 3];
const ICC_DIRECTORY = join(import.meta.dirname, 'fixtures');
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const rasters = (random: RandomSource) => Array.map(RASTER_SIZES, ({ width, height }) => Raster.make({ width, height, space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: random.fork(`raster ${width}x${height}`).bytes(width * height * 4) }));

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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color', () => {
    it('raster channel layout scaling', async ({ bench, random }) => {
        const rows = Array.map(rasters(random), (input) => [
            BenchmarkCase.sync(bench, `raster.reorder ${input.width}x${input.height} RGBA→BGRA`, {
                work: () => input.reorder(['b', 'g', 'r', 'a']),
                validate: (output) => {
                    assertAlpha(input, output);
                    assert.strictEqual(output.channels.order.join(''), 'bgra');
                    assert.isTrue(output.data.every((channel, index) => channel === input.data[index - (index % 4) + Array.getUnsafe(PERMUTATION, index % 4)]));
                },
                fingerprint: Struct.get('data'),
            }),
        ]);
        await Oracle.scale(bench, rows);
    });

    it('raster color space conversion scaling', { timeout: 900_000 }, async ({ bench, random }) => {
        const rows = Array.map(rasters(random), (input) => [
            BenchmarkCase.sync(bench, `raster.map ${input.width}x${input.height} sRGB→P3`, {
                work: () => input.map(spaces.P3, (plain) => to(plain, spaces.P3)),
                validate: (output) => assertMap(input, output, { transform: (color) => color.to(spaces.P3), tolerance: 1 }),
                fingerprint: Struct.get('data'),
            }),
        ]);
        await Oracle.scale(bench, rows);
    });

    it('3D LUT image application scaling', { timeout: 900_000 }, async ({ bench, random }) => {
        const lut = Result.getOrThrow(Lut.of(gradeP3, { input: spaces.sRGB, output: spaces.P3, size: 33 }));
        const rows = Array.map(rasters(random), (input) => [
            BenchmarkCase.sync(bench, `lut.apply 33³ ${input.width}x${input.height} sRGB→P3 grade`, {
                work: () => lut.apply(input),
                validate: (output) => assertMap(input, output, { transform: gradeP3, tolerance: 3 }),
                fingerprint: Struct.get('data'),
            }),
        ]);
        await Oracle.scale(bench, rows);
    });

    it('3D LUT synthesis and gamut surface queries', async ({ bench, random }) => {
        const queries = Array.makeBy(10_000, () => ({ lightness: random.next(), hue: random.float(0, 360) }));
        const levels = Array.makeBy(33, (index) => index / 32);
        const surface = Array.prepend(
            Array.flatMap(levels, (r) => Array.flatMap(levels, (g): PlainColorObject[] => levels.flatMap((b) => (r === 0 || r === 1 || g === 0 || g === 1 || b === 0 || b === 1 ? [{ space: spaces.sRGB, coords: [r, g, b], alpha: 1 }] : [])))),
            Color.of(spaces.sRGB, [0, 0, 0]).toPlain(),
        );
        const resolution = Schema.decodeSync(GamutBoundary.Resolution)(72);
        const boundary = GamutBoundary.fromSurface(surface, resolution);
        assert.isAbove(boundary.volume(), 0);
        assert.deepStrictEqual([boundary.maxChroma(0, 0), boundary.maxChroma(1, 0)], [0, 0]);
        assert.isAbove(boundary.maxChroma(0.5, 30), 0);
        const probes = Array.makeBy(32, () => Color.of(spaces.sRGB, [random.next(), random.next(), random.next()]));
        const cases = Array.map(Array.make(17, 33, 65), (size) => [
            BenchmarkCase.sync(bench, `lut.build ${size}³ sRGB→P3 grade`, {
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
        const scan = (gamut: GamutBoundary, count: number) => queries.slice(0, count).map(({ lightness, hue }) => gamut.maxChroma(lightness, hue));
        const reference = queries.map(({ lightness, hue }) => {
            const position = (hue / 360) * boundary.hues.length;
            const lower = Math.floor(position);
            const at = (index: number) => {
                const leaf = Array.getUnsafe(boundary.hues, index % boundary.hues.length);
                return Option.match(
                    Array.findFirst(Array.window(leaf.boundary, 2), ([[low], [high]]) => Number.between(lightness, { minimum: low, maximum: high })),
                    {
                        onNone: () => 0,
                        onSome: ([[low, a], [high, b]]) => (high === low ? a : a + ((lightness - low) / (high - low)) * (b - a)),
                    },
                );
            };
            return at(lower) * (1 - position + lower) + at(lower + 1) * (position - lower);
        });
        const assertChroma = (values: readonly number[], count: number) => {
            assert.strictEqual(values.length, count);
            assert.isAbove(Number.sumAll(values), count * 0.05);
            assert.isTrue(values.every((value, index) => value >= 0 && Math.abs(value - Array.getUnsafe(reference, index)) < 1e-8));
        };
        await Oracle.scale(bench, cases);
        await BenchmarkCase.sync(bench, 'gamut.surface 33³ + 10k chroma queries', {
            work: () => {
                const gamut = GamutBoundary.fromSurface(surface, resolution);
                return scan(gamut, queries.length);
            },
            validate: (values) => assertChroma(values, queries.length),
        }).run();
        await Oracle.scale(
            bench,
            Array.map(Array.make(1000, 10_000), (count) => [BenchmarkCase.sync(bench, `gamut.maxChroma ${count} queries`, { work: () => scan(boundary, count), validate: (values) => assertChroma(values, count) })]),
        );
    });

    it('ICC profile decode and Display P3 print proof', { timeout: 900_000 }, async ({ bench, random }) => {
        const [p3Bytes, cmykBytes] = await Effect.runPromise(FileSystem.FileSystem.use((fs) => Effect.all([fs.readFile(join(ICC_DIRECTORY, 'DisplayP3-v4.icc')), fs.readFile(join(ICC_DIRECTORY, 'FOGRA39L_coated.icc'))])).pipe(Effect.provide(layer)));
        const p3 = Result.getOrThrow(IccProfile.decode(p3Bytes));
        const cmyk = Result.getOrThrow(IccProfile.decode(cmykBytes));
        using srgbToP3 = Result.getOrThrow(IccTransform.of([Result.getOrThrow(IccProfile.builtin('*sRGB')), p3], { buildLut: true }));
        using press = Result.getOrThrow(IccTransform.of([p3, cmyk]));
        using display = Result.getOrThrow(IccTransform.of([cmyk, p3]));
        const whiteInk = press.convertChannels([1, 1, 1]).pipe(Result.getOrThrow, Number.sumAll);
        const blackInk = press.convertChannels([0, 0, 0]).pipe(Result.getOrThrow, Number.sumAll);
        assert.deepStrictEqual([press.inputChannels, press.outputChannels, display.inputChannels, display.outputChannels], [3, 4, 4, 3]);
        assert.isAbove(blackInk, whiteInk + 0.5);
        const swatches = Array.makeBy(10_000, (index) =>
            Option.match(proofProbe(index), {
                onNone: () => [random.next(), random.next(), random.next()],
                onSome: ({ rgb }) => rgb.map((channel) => channel / 255),
            }),
        );
        const proof = (count: number) =>
            swatches.slice(0, count).map((rgb) => {
                const ink = Result.getOrThrow(press.convertChannels(rgb));
                return [...ink, ...Result.getOrThrow(display.convertChannels(ink))];
            });
        const reference = proof(swatches.length);
        const conversionCases = Array.map(rasters(random), (input) => [
            BenchmarkCase.sync(bench, `icc.convertBuffer ${input.width}x${input.height} sRGB→P3`, {
                work: () => Result.getOrThrow(srgbToP3.convertBuffer(input)),
                validate: (output) => {
                    assert.instanceOf(output, Raster);
                    assertMap(input, output, { transform: (color) => color.to(spaces.P3), tolerance: 3 });
                },
                fingerprint: Struct.get('data'),
            }),
        ]);
        const proofCases = Array.map(Array.make(1000, 10_000), (count) => [
            BenchmarkCase.sync(bench, `icc.proof P3→CMYK→P3 ${count} colors`, {
                work: () => proof(count),
                validate: (colors) => {
                    assert.strictEqual(colors.length, count);
                    assert.isTrue(colors.every((channels, index) => channels.length === 7 && channels.every((channel, offset) => Number.between(channel, { minimum: 0, maximum: 1 }) && Math.abs(channel - Array.getUnsafe(Array.getUnsafe(reference, index), offset)) < 1e-6)));
                    assert.isTrue(
                        colors.every((channels, index) =>
                            Option.match(proofProbe(index), {
                                onNone: () => true,
                                onSome: ({ proof: expected }) => channels.every((value, offset) => Math.abs(value * 255 - Array.getUnsafe(expected, offset)) <= 3),
                            }),
                        ),
                    );
                },
            }),
        ]);
        await bench.compare(
            BenchmarkCase.sync(bench, 'icc.decode ICC v4 Display P3 matrix profile', {
                work: () => Result.getOrThrow(IccProfile.decode(p3Bytes)),
                validate: (profile) => {
                    assert.deepStrictEqual([profile.version.major, profile.header.profileClass, profile.header.dataSpace, profile.header.pcs], [4, 'mntr', 'RGB', 'XYZ']);
                    assert.isTrue(Option.contains(profile.space, spaces.P3));
                },
                fingerprint: (profile) => [profile.version.major, profile.header.dataSpace, profile.header.pcs, profile.header.profileClass],
            }),
            BenchmarkCase.sync(bench, 'icc.decode ICC v2 FOGRA39L CMYK LUT profile', {
                work: () => Result.getOrThrow(IccProfile.decode(cmykBytes)),
                validate: (profile) => assert.deepStrictEqual([profile.version.major, profile.header.profileClass, profile.header.dataSpace, profile.header.pcs], [2, 'prtr', 'CMYK', 'LAB']),
                fingerprint: (profile) => [profile.version.major, profile.header.dataSpace, profile.header.pcs, profile.header.profileClass],
            }),
        );
        await Oracle.scale(bench, conversionCases);
        await Oracle.scale(bench, proofCases);
    });

    it('spectral pigment recipes', async ({ bench, random }) => {
        const palette = Array.make(Pigment.fromColor(Color.of(spaces.sRGB, [0.95, 0.95, 0.94])), Pigment.fromColor(Color.of(spaces.sRGB, [0.95, 0.78, 0.08])), Pigment.fromColor(Color.of(spaces.sRGB, [0.08, 0.28, 0.76])));
        const targets = Array.makeBy(200, () => {
            const weights = Array.map(palette, () => random.float(0.05, 1.05));
            return { spectrum: Pigment.mix(Schema.decodeSync(Pigment.Mixture)(Array.zip(palette, weights))).reflectance(), concentrations: weights.map((weight) => weight / Number.sumAll(weights)) };
        });
        const rows = Array.map(Array.make(10, 200), (count) => [
            BenchmarkCase.sync(bench, `pigment.recipe ${count} measured target spectra`, {
                work: () => targets.slice(0, count).map((target) => Result.getOrThrow(Pigment.recipe(target.spectrum, palette))),
                validate: (recipes) => {
                    assert.strictEqual(recipes.length, count);
                    assert.isTrue(recipes.every(({ concentrations }) => concentrations.length === palette.length && Math.abs(Number.sumAll(concentrations) - 1) < 1e-6));
                    assert.isTrue(recipes.every(({ concentrations }, index) => concentrations.every((weight, component) => weight >= 0 && Math.abs(weight - Array.getUnsafe(Array.getUnsafe(targets, index).concentrations, component)) < 1e-4)));
                    assert.isTrue(recipes.every(({ distance }) => distance < 1e-4));
                    assert.isTrue(recipes.every(({ color }, index) => color.deltaE(Array.getUnsafe(targets, index).spectrum.color()) < 1e-4));
                },
                fingerprint: (recipes) => recipes.map(Struct.get('concentrations')),
            }),
        ]);
        await Oracle.scale(bench, rows);
    });
});
