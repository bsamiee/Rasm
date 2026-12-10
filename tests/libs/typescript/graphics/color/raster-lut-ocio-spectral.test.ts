import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorError } from '@rasm/color/errors';
import { Lut } from '@rasm/color/image/lut';
import { Ocio } from '@rasm/color/image/ocio';
import { Raster } from '@rasm/color/image/raster';
import { Pigment } from '@rasm/color/spectral/pigment';
import { Spectrum } from '@rasm/color/spectral/spectrum';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Result } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color raster, LUT, OCIO, and spectral pigments', () => {
    it.each([
        { label: 'Uint8Array', data: new Uint8Array([255, 128, 0]), scale: 255 },
        { label: 'Uint8ClampedArray', data: new Uint8ClampedArray([255, 128, 0]), scale: 255 },
        { label: 'Uint16Array', data: new Uint16Array([65_535, 32_768, 0]), scale: 65_535 },
        { label: 'Float16Array', data: new Float16Array([1.5, 0.5, 0]), scale: 1 },
        { label: 'Float32Array', data: new Float32Array([2.5, 0.5, -0.1]), scale: 1 },
    ])('handles Raster $label samples, preserving HDR floats and clamping integer formats', ({ data, scale }) => {
        const raster = Raster.make({
            width: 1,
            height: 1,
            space: spaces.sRGB,
            channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
            data,
        });
        assert.strictEqual(Raster.scale(data), scale);
        const mapped = raster.map(spaces.sRGB, (plain) => ({ ...plain, coords: [(plain.coords[0] ?? 0) * 2, plain.coords[1] ?? 0, plain.coords[2] ?? 0] }));
        assert.strictEqual(mapped.data[Symbol.toStringTag], data[Symbol.toStringTag]);
        assert.isTrue(scale === 1 ? (mapped.data[0] ?? 0) > 2 : mapped.data[0] === scale);
    });

    it.effect(
        'keeps premultiplied alpha=0 finite without NaN, reorders channel layouts, and validates ImageData',
        Effect.fnUntraced(function* () {
            const zeroAlpha = Raster.make({
                width: 1,
                height: 1,
                space: spaces.sRGB,
                channels: Raster.Channels.cases.Premultiplied.make({ order: ['r', 'g', 'b', 'a'] }),
                data: new Uint8Array([0, 0, 0, 0]),
            });
            const plain = zeroAlpha.toPlain();
            assert.deepStrictEqual(plain[0]?.coords, [0, 0, 0]);
            assert.strictEqual(plain[0]?.alpha, 0);

            const bgra = Raster.make({
                width: 1,
                height: 1,
                space: spaces.sRGB,
                channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }),
                data: new Uint8Array([10, 20, 30, 40]),
            }).reorder(['b', 'g', 'r', 'a']);
            assert.deepStrictEqual([...bgra.data], [30, 20, 10, 40]);

            const addedAlpha = Raster.make({
                width: 1,
                height: 1,
                space: spaces.sRGB,
                channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
                data: new Uint8Array([10, 20, 30]),
            }).reorder(['r', 'g', 'b', 'a']);
            assert.deepStrictEqual([...addedAlpha.data], [10, 20, 30, 255]);
            assert.strictEqual(addedAlpha.channels._tag, 'Straight');

            const fromImg = yield* Effect.fromResult(Raster.fromImageData({ width: 1, height: 1, data: new Uint8ClampedArray([10, 20, 30, 255]), colorSpace: 'display-p3' }));
            assert.strictEqual(fromImg.space, spaces.P3);

            assert.strictEqual(Result.getOrThrow(Result.flip(Raster.fromImageData({ width: 1, height: 1, data: new Uint8ClampedArray([1, 2, 3, 4]), colorSpace: 'unknown-rgb' }))).reason._tag, 'Parse');
            assert.strictEqual(Result.getOrThrow(Result.flip(Raster.fromImageData({ width: 2, height: 2, data: new Uint8ClampedArray([1, 2, 3, 4]) }))).reason._tag, 'Codec');
        }),
    );

    it.effect(
        'builds 3D Lut, applies to Color and Raster, exports .cube, and generates OCIO configs with xyz-d65 reference (color-space/ocio patch)',
        Effect.fnUntraced(function* () {
            const lut = yield* Effect.fromResult(
                Lut.of((color) => Color.of(spaces.sRGB, [color.coords[0] ?? 0, (color.coords[1] ?? 0) * 0.5, color.coords[2] ?? 0]), {
                    input: spaces.sRGB,
                    output: spaces.sRGB,
                    size: 5,
                }),
            );
            assert.isBelow(lut.deviation.max, 1e-4);

            const applied = lut.apply(Color.of(spaces.sRGB, [0.8, 0.6, 0.2]));
            assert.closeTo(applied.coords[0] ?? Number.NaN, 0.8, 1e-3);
            assert.closeTo(applied.coords[1] ?? Number.NaN, 0.3, 1e-3);
            assert.closeTo(applied.coords[2] ?? Number.NaN, 0.2, 1e-3);

            const rasterOut = lut.apply(
                Raster.make({
                    width: 1,
                    height: 1,
                    space: spaces.sRGB,
                    channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
                    data: new Uint8Array([200, 100, 50]),
                }),
            );
            assert.closeTo(rasterOut.data[1] ?? 0, 50, 2);

            const cubeText = lut.toCube({ title: 'Half Green' });
            assert.include(cubeText, 'TITLE "Half Green"');
            assert.include(cubeText, 'LUT_3D_SIZE 5');

            const ocioXyz = yield* Effect.fromResult(Ocio.config({ looks: { HalfGreen: lut }, reference: 'xyz-d65' }));
            const ocioAces = yield* Effect.fromResult(Ocio.config({ looks: { HalfGreen: lut }, reference: 'aces2065-1' }));

            assert.include(ocioXyz.yaml, 'scene reference CIE XYZ D65');
            assert.include(ocioXyz.yaml, 'reference: CIE XYZ');
            assert.include(ocioAces.yaml, 'scene reference ACES2065-1');
            assert.include(ocioXyz.yaml, 'name: HalfGreen');
            assert.isAtLeast(Object.keys(ocioXyz.files).length, 1);
            assert.isTrue(Object.values(ocioXyz.files).some((text) => text.includes('LUT_3D_SIZE')));
        }),
    );

    it.effect(
        'computes Spectrum resampling, illuminant/observer XYZ, metamerism, Kubelka-Munk pigments, Saunderson surface, layers, calibration, and recipes',
        Effect.fnUntraced(function* () {
            const yellow = Color.of(spaces.sRGB, [1, 1, 0]);
            const blue = Color.of(spaces.sRGB, [0, 0, 1]);
            const red = Color.of(spaces.sRGB, [0.9, 0.1, 0.1]);

            const specA = Spectrum.fromColor(yellow);
            const specB = Spectrum.fromColor(blue);
            const resampled = specA.resample({ start: 400, step: 20, count: 16 });
            assert.strictEqual(resampled.values.length, 16);
            assert.closeTo(specA.metamerism(specA, { reference: 'D65', test: 'A' }).reference, 0, 1e-9);
            assert.isAbove(specA.metamerism(specB, { reference: 'D65', test: 'A' }).test, 10);

            const pigmentFromRef = Pigment.fromReflectance(specA);
            const roundTripRef = pigmentFromRef.reflectance();
            Array.zip(roundTripRef.values, specA.values).forEach(([got, want]) => {
                assert.closeTo(got, want, 1e-6, 'Kubelka-Munk reflectance roundtrip');
            });

            const darkPigment = Pigment.fromColor(Color.of(spaces.sRGB, [0.05, 0.05, 0.05]));
            const matte = darkPigment.reflectance().values[10] ?? 0;
            const glossy = darkPigment.reflectance({ surface: { refractiveIndex: 1.5 } }).values[10] ?? 0;
            assert.isAbove(glossy, matte + 0.02, 'Saunderson external Fresnel adds ~4% surface reflection');

            const yellowPigment = Pigment.fromColor(yellow);
            const bluePigment = Pigment.fromColor(blue);
            const whitePigment = Pigment.fromColor(Color.of(spaces.sRGB, [0.95, 0.95, 0.95]));
            const mixedOklch = Pigment.mix(
                Pigment.Mixture.make([
                    [yellowPigment, 1],
                    [bluePigment, 1],
                ]),
            )
                .color()
                .to(spaces.OKLCH);
            assert.isAtLeast(mixedOklch.coords[2] ?? 0, 120);
            assert.isAtMost(mixedOklch.coords[2] ?? 360, 160);
            assert.isAbove(mixedOklch.coords[1] ?? 0, 0.05);

            const blackSubstrate = Spectrum.make({ start: 380, step: 10, values: Array.makeBy(specA.values.length, () => 0.01) });
            const zeroCoat = yellowPigment.layer(blackSubstrate, 0);
            assert.closeTo(zeroCoat.values[10] ?? 0, 0.01, 1e-6, 'zero-thickness coat equals substrate');
            assert.isBelow(yellowPigment.opacity(0.05), yellowPigment.opacity(2));
            assert.isAtMost(yellowPigment.opacity(10), 1.0001);

            const truePigment = Pigment.fromColor(red);
            const tintSpectrum = Pigment.mix(
                Pigment.Mixture.make([
                    [truePigment, 0.3],
                    [whitePigment, 0.7],
                ]),
            ).reflectance();
            const calibrated = yield* Effect.fromResult(Pigment.calibrate(truePigment.reflectance(), { reflectance: tintSpectrum, concentration: 0.3 }, whitePigment));
            assert.closeTo(calibrated.color().deltaE(truePigment.color(), 'OK'), 0, 1e-4, 'calibrated pigment matches masstone');

            const palette = [yellowPigment, bluePigment, whitePigment] as const;
            const targetMix = Pigment.mix(
                Pigment.Mixture.make([
                    [yellowPigment, 0.5],
                    [bluePigment, 0.3],
                    [whitePigment, 0.2],
                ]),
            );
            const solved = yield* Effect.fromResult(Pigment.recipe(targetMix.color(), palette));
            assert.closeTo(solved.concentrations.reduce((a, b) => a + b, 0), 1, 1e-6);
            assert.isBelow(solved.color.deltaE(targetMix.color(), 'OK'), Color.jnd);

            const unsolved = Result.getOrThrow(Result.flip(Pigment.recipe(Color.of(spaces.sRGB, [1, 0, 1]), [yellowPigment, whitePigment])));
            assert.instanceOf(unsolved, ColorError);
            assert.strictEqual(unsolved.reason._tag, 'Unsolved');
        }),
    );
});
