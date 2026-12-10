import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorError } from '@rasm/color/errors';
import { GamutBoundary } from '@rasm/color/icc/gamut-boundary';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Raster } from '@rasm/color/image/raster';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color ICC profiles, transforms, and gamut boundaries', () => {
    it.effect(
        'synthesizes, decodes, extracts, and validates ICC v2.4 Display P3 profiles and rejects corrupt bytes',
        Effect.fnUntraced(function* () {
            const synthesized = yield* Effect.fromResult(IccProfile.synthesize(spaces.P3, { description: 'Display P3' }));
            const { bytes } = yield* Schema.decodeUnknownEffect(IccProfile.fields.source.cases.Bytes)(synthesized.source);
            const headerView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
            assert.deepStrictEqual([headerView.getUint32(8, false), headerView.getUint32(36, false)], [0x02_40_00_00, 0x61_63_73_70]);

            const decoded = yield* Effect.fromResult(IccProfile.decode(bytes));
            assert.deepStrictEqual([decoded.description, decoded.version.major, decoded.header], [Option.some('Display P3'), 2, { profileClass: 'mntr', dataSpace: 'RGB', pcs: 'XYZ' }]);
            assert.strictEqual(Option.getOrUndefined(decoded.space), spaces.P3);

            const padded = new Uint8Array(16 + bytes.byteLength);
            padded.set(bytes, 16);
            const extracted = yield* Effect.fromResult(IccProfile.extract(padded));
            assert.deepStrictEqual(extracted.description, Option.some('Display P3'));

            const badDecode = Result.getOrThrow(Result.flip(IccProfile.decode(new Uint8Array(16))));
            assert.instanceOf(badDecode, ColorError);
            assert.strictEqual(badDecode.reason._tag, 'Profile');

            const badExtract = Result.getOrThrow(Result.flip(IccProfile.extract(new Uint8Array([1, 2, 3, 4]))));
            assert.strictEqual(badExtract.reason._tag, 'Profile');
        }),
    );

    it.effect(
        'converts channels, colors, straight/premultiplied/16-bit/device buffers, soft proofs, gamut checks, and portable LUTs with using disposal',
        Effect.fnUntraced(function* () {
            const p3 = yield* Effect.fromResult(IccProfile.synthesize(spaces.P3, { description: 'Display P3' }));
            const srgb = yield* Effect.fromResult(IccProfile.builtin('*sRGB'));

            using p3ToSrgb = yield* Effect.fromResult(IccTransform.of([p3, srgb], { intent: 'relative', BPC: true, buildLut: true }));
            assert.strictEqual(p3ToSrgb.inputChannels, 3);
            assert.strictEqual(p3ToSrgb.outputChannels, 3);
            assert.isTrue(p3ToSrgb.usesBpc);
            assert.isTrue(p3ToSrgb.hasLut);

            const wrongArity = Result.getOrThrow(Result.flip(p3ToSrgb.convertChannels([1, 0])));
            assert.strictEqual(wrongArity.reason._tag, 'Range');

            const converted = yield* Effect.fromResult(p3ToSrgb.convertChannels([0.917_487_56, 0.200_286_81, 0.138_560_59]));
            Array.zip(converted, [1, 0, 0]).forEach(([got, want], channel) => {
                assert.closeTo(got, want, 0.005, `ICC P3->sRGB[${channel}]`);
            });

            const convertedColor = yield* Effect.fromResult(p3ToSrgb.convert(Color.of(spaces.P3, [0.917_487_56, 0.200_286_81, 0.138_560_59], 0.75)));
            assert.strictEqual(convertedColor.space, spaces.sRGB);
            assert.strictEqual(convertedColor.alpha, 0.75);
            assert.closeTo(convertedColor.coords[0] ?? Number.NaN, 1, 0.01);

            const straight = Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: new Uint8Array([234, 51, 35, 180]) });
            const straightOut = yield* Effect.fromOption(Option.liftPredicate(yield* Effect.fromResult(p3ToSrgb.convertBuffer(straight)), Schema.is(Raster)));
            assert.deepStrictEqual([straightOut.space, straightOut.channels, straightOut.data.length, straightOut.data[3]], [spaces.sRGB, straight.channels, 4, 180]);
            assert.closeTo(straightOut.data[0] ?? 0, 255, 3);
            assert.closeTo(straightOut.data[1] ?? 255, 0, 3);
            assert.closeTo(straightOut.data[2] ?? 255, 0, 3);

            const premul = Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Premultiplied.make({ order: ['r', 'g', 'b', 'a'] }), data: new Uint8Array([117, 25, 18, 128]) });
            const premulOut = yield* Effect.fromOption(Option.liftPredicate(yield* Effect.fromResult(p3ToSrgb.convertBuffer(premul)), Schema.is(Raster)));
            assert.strictEqual(premulOut.channels._tag, 'Premultiplied');
            assert.strictEqual(premulOut.data[3], 128);

            const opaque16 = Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }), data: new Uint16Array([60_128, 13_126, 9_081]) });
            const addedAlpha = yield* Effect.fromOption(Option.liftPredicate(yield* Effect.fromResult(p3ToSrgb.convertBuffer(opaque16, IccTransform.Alpha.Added())), Schema.is(Raster)));
            assert.strictEqual(addedAlpha.channels._tag, 'Straight');
            assert.strictEqual(addedAlpha.data[3], 65_535);

            const flattened = yield* Effect.fromOption(Option.liftPredicate(yield* Effect.fromResult(p3ToSrgb.convertBuffer(straight, IccTransform.Alpha.Flattened({ background: Color.of(spaces.P3, [1, 1, 1]) }))), Schema.is(Raster)));
            assert.strictEqual(flattened.channels._tag, 'Opaque');
            assert.strictEqual(flattened.data.length, 3);

            const floatRaster = Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }), data: new Float32Array([0.5, 0.5, 0.5]) });
            assert.strictEqual(Result.getOrThrow(Result.flip(p3ToSrgb.convertBuffer(floatRaster))).reason._tag, 'Transform');

            const deviceOut = yield* Effect.fromResult(p3ToSrgb.convertBuffer(IccTransform.Device.make({ channels: 3, data: new Uint8Array([234, 51, 35]) })));
            assert.isFalse(Schema.is(Raster)(deviceOut));

            using proof = yield* Effect.fromResult(IccTransform.of([p3, srgb, p3], { intent: 'relative', proofingIntent: 'relative', BPC: true }));
            const proofed = yield* Effect.fromResult(proof.convertChannels([1, 0, 0]));
            Array.zip(proofed, [0.9175, 0.2003, 0.1386]).forEach(([got, want], channel) => {
                assert.closeTo(got, want, 0.005, `Soft-proof[${channel}]`);
            });

            using gamutMarked = yield* Effect.fromResult(
                IccTransform.of([p3, srgb], {
                    intent: 'relative',
                    gamut: IccTransform.GamutCheck.cases.Replace.make({ limit: 2, color: Color.of(spaces.sRGB, [0, 1, 1]) }),
                }),
            );
            const markedOut = yield* Effect.fromOption(
                Option.liftPredicate(
                    yield* Effect.fromResult(
                        gamutMarked.convertBuffer(
                            Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }), data: new Uint8Array([255, 0, 0]) }),
                        ),
                    ),
                    Schema.is(Raster),
                ),
            );
            assert.isAbove(markedOut.data[1] ?? 0, 150, 'out-of-gamut P3 red replaced with cyan marker');

            const lutJson = yield* Effect.fromResult(p3ToSrgb.toPortableLut({ dataType: 'u8' }));
            using restored = yield* Effect.fromResult(IccTransform.fromPortableLut(lutJson));
            const restoredChannels = yield* Effect.fromResult(restored.convertChannels([0.917_487_56, 0.200_286_81, 0.138_560_59]));
            assert.closeTo(restoredChannels[0] ?? Number.NaN, 1, 0.02);
        }),
    );

    it.effect(
        'measures GamutBoundary cusp, hue wrap-around maxChroma, containment, and Lab volume (P3 > sRGB)',
        Effect.fnUntraced(function* () {
            const p3 = yield* Effect.fromResult(IccProfile.synthesize(spaces.P3, { description: 'Display P3' }));
            const srgb = yield* Effect.fromResult(IccProfile.builtin('*sRGB'));
            const res = GamutBoundary.Resolution.make(8);
            const p3Gamut = yield* Effect.fromResult(p3.gamut({ resolution: res }));
            const srgbGamut = yield* Effect.fromResult(srgb.gamut({ resolution: res }));

            assert.isAbove(p3Gamut.volume(), srgbGamut.volume(), 'P3 Lab volume exceeds sRGB');
            assert.isAbove(p3Gamut.maxChroma(0.6, 359), 0, 'hue wrap-around near 360');
            assert.isAbove(p3Gamut.maxChroma(0.6, -1), 0, 'negative hue wraps around');
            assert.closeTo(p3Gamut.maxChroma(0.6, 359), p3Gamut.maxChroma(0.6, -1), 1e-12);
            assert.isTrue(srgbGamut.contains(Color.of(spaces.sRGB, [0.5, 0.5, 0.5])));
            assert.isFalse(srgbGamut.contains(Color.of(spaces.OKLCH, [0.65, 0.45, 29])));
            assert.isAbove(p3Gamut.cusp(-15).coords[1] ?? 0, 0.1);
        }),
    );
});
