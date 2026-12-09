import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Raster } from '@rasm/color/image/raster';
import { Pigment } from '@rasm/color/spectral/pigment';
import { spaces } from 'colorjs.io/fn';
import { Array, Effect, Option, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/color ICC and pigments', () => {
    it.effect(
        'synthesizes, decodes, and extracts ICC v2.4 Display P3 profiles, runs device/buffer/soft-proof transforms, and mixes pigments via Kubelka-Munk',
        Effect.fnUntraced(function* () {
            const synthesized = yield* Effect.fromResult(IccProfile.synthesize(spaces.P3, { description: 'Display P3' }));
            const { bytes } = yield* Schema.decodeUnknownEffect(IccProfile.fields.source.cases.Bytes)(synthesized.source);
            const headerView = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
            assert.deepStrictEqual([headerView.getUint32(8, false), headerView.getUint32(36, false)], [0x02_40_00_00, 0x61_63_73_70]);

            const decoded = yield* Effect.fromResult(IccProfile.decode(bytes));
            assert.deepStrictEqual([decoded.description, decoded.version.major, decoded.header], [Option.some('Display P3'), 2, { profileClass: 'mntr', dataSpace: 'RGB', pcs: 'XYZ' }]);

            const padded = new Uint8Array(16 + bytes.byteLength);
            padded.set(bytes, 16);
            const extracted = yield* Effect.fromResult(IccProfile.extract(padded));
            assert.deepStrictEqual(extracted.description, Option.some('Display P3'));

            const srgb = yield* Effect.fromResult(IccProfile.builtin('*sRGB'));
            const p3ToSrgb = yield* Effect.fromResult(IccTransform.of([extracted, srgb], { intent: 'relative', BPC: true, buildLut: true }));
            assert.strictEqual(p3ToSrgb.inputChannels, 3);

            const converted = yield* Effect.fromResult(p3ToSrgb.convertChannels([0.91748756, 0.20028681, 0.13856059]));
            Array.zip(converted, [1, 0, 0]).forEach(([got, want], channel) => {
                assert.closeTo(got, want, 0.01, `ICC P3->sRGB[${channel}]`);
            });

            const rgbaInput = Raster.make({ width: 1, height: 1, space: spaces.P3, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: new Uint8Array([234, 51, 35, 180]) });
            const rgbaOutput = yield* Effect.fromOption(Option.liftPredicate(yield* Effect.fromResult(p3ToSrgb.convertBuffer(rgbaInput)), Schema.is(Raster)));
            assert.instanceOf(rgbaOutput, Raster);
            assert.deepStrictEqual([rgbaOutput.space, rgbaOutput.channels, rgbaOutput.data.length, rgbaOutput.data[3]], [spaces.sRGB, rgbaInput.channels, 4, 180]);
            assert.isAtLeast(rgbaOutput.data[0] ?? 0, 250);
            assert.isAtMost(rgbaOutput.data[1] ?? 255, 8);
            assert.isAtMost(rgbaOutput.data[2] ?? 255, 8);

            const proofTransform = yield* Effect.fromResult(IccTransform.of([decoded, srgb, decoded], { intent: 'relative', proofingIntent: 'relative', BPC: true }));
            const proofed = yield* Effect.fromResult(proofTransform.convertChannels([1, 0, 0]));
            Array.zip(proofed, [0.9175, 0.2003, 0.1386]).forEach(([got, want], channel) => {
                assert.closeTo(got, want, 0.01, `Soft-proof[${channel}]`);
            });

            const [yellow, blue] = yield* Effect.all([Effect.fromResult(Color.parse('#ffff00')), Effect.fromResult(Color.parse('#0000ff'))]);
            const mixedOklch = Pigment.mix(
                Pigment.Mixture.make([
                    [Pigment.fromColor(yellow), 1],
                    [Pigment.fromColor(blue), 1],
                ]),
            )
                .color()
                .to(spaces.OKLCH);
            assert.isAtLeast(mixedOklch.coords[2] ?? 0, 120);
            assert.isAtMost(mixedOklch.coords[2] ?? 360, 160);
            assert.isAbove(mixedOklch.coords[1] ?? 0, 0.05);
        }),
    );
});
