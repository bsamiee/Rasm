import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Color } from '@rasm/color/color';
import { IccProfile } from '@rasm/color/icc/profile';
import { IccTransform } from '@rasm/color/icc/transform';
import { Bitmap } from '@rasm/color/image/bitmap';
import { spaces, to } from 'colorjs.io/fn';
import { Array, Effect, ErrorReporter, Result } from 'effect';
import { deviations } from '#/deviations';

// --- [TYPES] ---------------------------------------------------------------------------

const { Opaque, Straight, Premultiplied } = Bitmap.Channels.cases;

// --- [FIXTURES] ------------------------------------------------------------------------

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

const RGB = Opaque.make({ order: ['r', 'g', 'b'] });
const RGBA = Straight.make({ order: ['r', 'g', 'b', 'a'] });
const BGRA = Straight.make({ order: ['b', 'g', 'r', 'a'] });
const COVERED = Premultiplied.make({ order: ['r', 'g', 'b', 'a'] });

const RED = Color.of(spaces.sRGB, [1, 0, 0]);
const RED_IN_P3 = [0.917488, 0.200287, 0.138561] as const;
const pixel = (channels: Bitmap['channels'], data: Bitmap['data'], space: Bitmap['space'] = spaces.P3) => Bitmap.make({ width: 1, height: 1, space, channels, data });

const toSrgb = (options?: Parameters<typeof IccTransform.of>[1]) => Result.flatMap(Result.all([IccProfile.synthesize(spaces.P3), IccProfile.builtin('*sRGB')]), (profiles) => IccTransform.of(profiles, { intent: 'relative', BPC: true, ...options })).pipe(Effect.fromResult);

// --- [TESTS] ---------------------------------------------------------------------------

describe(IccTransform, () => {
    it.effect(
        'converts sRGB red from its CSS Color 4 coordinates in Display P3 and keeps its alpha',
        Effect.fnUntraced(function* () {
            using transform = yield* toSrgb();
            assert.deepStrictEqual(deviations(yield* Effect.fromResult(transform.applyChannels(RED_IN_P3)), [1, 0, 0], 0.005), []);
            const converted = yield* Effect.fromResult(transform.apply(Color.of(spaces.P3, RED_IN_P3, 0.75)));
            assert.strictEqual(converted.space, spaces.sRGB);
            assert.deepStrictEqual(deviations([...converted.coords, converted.alpha], [1, 0, 0, 0.75], 0.005), []);
        }),
    );

    it.effect(
        'refuses channels its profile does not have',
        Effect.fnUntraced(function* () {
            using transform = yield* toSrgb();
            const error = transform.applyChannels([1, 0]).pipe(Result.flip, Result.getOrThrow);
            assert.deepStrictEqual(error.reason, { _tag: 'Range', expected: 3, received: 2 });
        }),
    );

    it.effect(
        'builds its lookup table ahead of use when asked',
        Effect.fnUntraced(function* () {
            using lazy = yield* toSrgb();
            using built = yield* toSrgb({ buildLut: true });
            assert.deepStrictEqual([lazy.hasLut, built.hasLut], [false, true]);
            assert.deepStrictEqual(deviations(yield* Effect.fromResult(built.applyChannels(RED_IN_P3)), [1, 0, 0], 0.005), []);
        }),
    );

    it.effect(
        'restores a transform from its portable lookup table',
        Effect.fnUntraced(function* () {
            using transform = yield* toSrgb();
            using restored = yield* Effect.fromResult(transform.toPortableLut({ dataType: 'u8' }).pipe(Result.flatMap(IccTransform.fromPortableLut)));
            const applied = yield* Effect.fromResult(restored.apply(Color.of(spaces.P3, RED_IN_P3)));
            assert.strictEqual(applied.space, spaces.sRGB);
            assert.isBelow(applied.deltaE(RED, 'OK'), Color.jnd);
        }),
    );

    it.effect.each([
        { name: 'straight 8-bit', input: pixel(RGBA, Uint8Array.of(234, 51, 35, 180)), output: undefined, channels: RGBA, expected: RED.withAlpha(180 / 255) },
        { name: 'straight 8-bit, blue first', input: pixel(BGRA, Uint8Array.of(35, 51, 234, 180)), output: undefined, channels: BGRA, expected: RED.withAlpha(180 / 255) },
        { name: 'premultiplied 8-bit', input: pixel(COVERED, Uint8Array.of(117, 25, 18, 128)), output: undefined, channels: COVERED, expected: RED.withAlpha(128 / 255) },
        { name: 'opaque 16-bit, adding alpha', input: pixel(RGB, Uint16Array.of(60_128, 13_126, 9081)), output: IccTransform.Alpha.Added(), channels: RGBA, expected: RED },
        { name: 'straight 8-bit, flattened over black', input: pixel(RGBA, Uint8Array.of(255, 255, 255, 128)), output: IccTransform.Alpha.Flattened({ background: Color.of(spaces.P3, [0, 0, 0]) }), channels: RGB, expected: Color.of(spaces.sRGB, [128 / 255, 128 / 255, 128 / 255]) },
    ] as const)(
        'converts a $name raster within a just noticeable difference',
        Effect.fnUntraced(function* ({ input, output, channels, expected }) {
            using transform = yield* toSrgb();
            const converted = yield* Effect.fromResult(transform.apply(input, output));
            assert.deepStrictEqual(converted.channels, channels);
            assert.strictEqual(converted.space, spaces.sRGB);
            const result = Color.fromPlain(yield* Effect.fromOption(Array.head(converted.toPlain())));
            assert.strictEqual(result.alpha, expected.alpha);
            assert.isBelow(result.deltaE(expected, 'OK'), Color.jnd);
        }),
    );

    it.effect.each([
        { name: '8-bit', data: Uint8Array.of(128, 128, 128) },
        { name: '16-bit', data: Uint16Array.of(32_896, 32_896, 32_896) },
    ])(
        'keeps a neutral of one transfer curve and white point at its $name code',
        Effect.fnUntraced(function* ({ data }) {
            using transform = yield* toSrgb();
            assert.deepStrictEqual(deviations((yield* Effect.fromResult(transform.toDevice(pixel(RGB, data)))).data, [...data], Bitmap.maxSample(data) / 255), []);
        }),
    );

    it.effect(
        'transforms each device pixel independently into the output profile',
        Effect.fnUntraced(function* () {
            using transform = yield* toSrgb();
            const p3 = [101, 149, 173] as const;
            const { channels, data } = yield* Effect.fromResult(transform.toDevice(IccTransform.DeviceBuffer.make({ channels: 3, data: Uint8Array.of(128, 128, 128, ...p3, 255, 255, 255) })));
            assert.strictEqual(channels, 3);
            assertInstanceOf(data, Uint8ClampedArray);
            const { coords } = to({ space: spaces.P3, coords: [p3[0] / 255, p3[1] / 255, p3[2] / 255], alpha: 1 }, spaces.sRGB);
            assert.deepStrictEqual(deviations(data, [128, 128, 128, ...coords.map((channel) => Math.round(Number(channel) * 255)), 255, 255, 255], 2), []);
        }),
    );

    it.effect.each([
        { name: 'floating point samples', input: pixel(RGB, Float32Array.of(0.5, 0.5, 0.5)), reason: { _tag: 'Transform' }, severity: 'Warn' },
        { name: 'a raster in another space than its profile', input: pixel(RGB, Uint8Array.of(128, 128, 128), spaces.sRGB), reason: { _tag: 'Profile' }, severity: 'Warn' },
        { name: 'a device buffer two channels too wide', input: IccTransform.DeviceBuffer.make({ channels: 5, data: new Uint8Array(5) }), reason: { _tag: 'Range', expected: 3, received: 5 }, severity: 'Info' },
    ] as const)(
        'refuses $name',
        Effect.fnUntraced(function* ({ input, reason, severity }) {
            using transform = yield* toSrgb();
            const error = transform.toDevice(input).pipe(Result.flip, Result.getOrThrow);
            assert.deepStrictEqual(error.reason, reason);
            assert.strictEqual(error[ErrorReporter.severity], severity);
        }),
    );

    it.effect(
        'separates Display P3 for a coated press and proofs the print as LittleCMS does',
        Effect.fnUntraced(function* () {
            const [p3, press] = yield* Effect.fromResult(Result.all([IccProfile.synthesize(spaces.P3), IccProfile.decode(readFileSync(join(import.meta.dirname, 'fixtures', 'FOGRA39L_coated.icc')))]));
            using separation = yield* Effect.fromResult(IccTransform.of([p3, press]));
            using proofing = yield* Effect.fromResult(IccTransform.of([press, p3]));
            const proofs = yield* Effect.fromResult(
                Result.all(
                    LITTLECMS_PROOFS.map(({ rgb }) =>
                        separation.applyChannels(rgb.map((channel) => channel / 255)).pipe(
                            Result.flatMap((inks) => Result.map(proofing.applyChannels(inks), (proofed) => [...inks, ...proofed])),
                            Result.map((channels) => channels.map((channel) => channel * 255)),
                        ),
                    ),
                ),
            );
            assert.deepStrictEqual(
                deviations(
                    proofs.flat(),
                    LITTLECMS_PROOFS.flatMap(({ proof }) => proof),
                    3,
                ),
                [],
            );
            const deviceBuffer = yield* Effect.fromResult(separation.toDevice(pixel(COVERED, Uint8Array.of(128, 0, 0, 128))));
            assert.deepStrictEqual(deviations(deviceBuffer.data, [0, 235, 255, 0, 128], 3), []);
        }),
    );

    it.effect(
        'proofs a Display P3 red as the sRGB red its print can reach',
        Effect.fnUntraced(function* () {
            const [p3, srgb] = yield* Effect.fromResult(Result.all([IccProfile.synthesize(spaces.P3), IccProfile.builtin('*sRGB')]));
            using proof = yield* Effect.fromResult(IccTransform.of([p3, srgb, p3], { BPC: true }));
            assert.deepStrictEqual(deviations(yield* Effect.fromResult(proof.applyChannels([1, 0, 0])), RED_IN_P3, 0.005), []);
        }),
    );

    it.effect(
        'paints a color outside the output gamut in the marker color and leaves one inside',
        Effect.fnUntraced(function* () {
            using transform = yield* toSrgb({ gamut: IccTransform.GamutCheck.cases.Replace.make({ limit: 2, color: Color.of(spaces.sRGB, [0, 1, 1]) }) });
            const checkedBitmap = yield* Effect.fromResult(transform.apply(Bitmap.make({ width: 2, height: 1, space: spaces.P3, channels: RGB, data: Uint8Array.of(255, 0, 0, 128, 128, 128) })));
            const [outside, inside] = checkedBitmap.toPlain().map(Color.fromPlain);
            assert.isDefined(outside);
            assert.isDefined(inside);
            assert.isBelow(outside.deltaE(Color.of(spaces.sRGB, [0, 1, 1]), 'OK'), Color.jnd);
            assert.isBelow(inside.deltaE(Color.of(spaces.sRGB, [0.5, 0.5, 0.5]), 'OK'), Color.jnd);
        }),
    );
});
