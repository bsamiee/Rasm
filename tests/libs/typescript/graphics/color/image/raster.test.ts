import { assert, describe, it } from '@effect/vitest';
import { Raster } from '@rasm/color/image/raster';
import { spaces } from 'colorjs.io/fn';
import { Option, Result } from 'effect';
import { deviations } from '#/deviations';

// --- [TYPES] ---------------------------------------------------------------------------

const { Opaque, Straight, Premultiplied } = Raster.Channels.cases;

// --- [FIXTURES] ------------------------------------------------------------------------

const RGB = Opaque.make({ order: ['r', 'g', 'b'] });
const RGBA = Straight.make({ order: ['r', 'g', 'b', 'a'] });
const pixel = (channels: Raster['channels'], data: Raster['data'], space: Raster['space'] = spaces.sRGB) => Raster.make({ width: 1, height: 1, space, channels, data });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Raster, () => {
    it.each([
        { name: 'clamps integer', data: Uint16Array.of(65_535, 32_768, 0), expected: [65_535, 16_384, 0] },
        { name: 'keeps extended range float', data: Float32Array.of(2.5, 0.5, -0.1), expected: [5, 0.25, -0.2] },
    ] as const)('$name samples a mapping takes out of range', ({ data, expected }) => {
        const mapped = pixel(RGB, data).map(spaces.sRGB, ({ coords: [red, green, blue], ...plain }) => ({ ...plain, coords: [Number(red) * 2, Number(green) / 2, Number(blue) - 0.1] }));
        assert.strictEqual(mapped.data[Symbol.toStringTag], data[Symbol.toStringTag]);
        assert.deepStrictEqual(deviations(mapped.data, expected, 1e-6), []);
    });

    it.each([
        { name: 'a half covered pixel', data: Uint8Array.of(64, 32, 0, 128), expected: [0.5, 0.25, 0, 128 / 255] },
        { name: 'a pixel without coverage', data: Uint8Array.of(200, 73, 19, 0), expected: [0, 0, 0, 0] },
    ] as const)('divides alpha out of $name', ({ data, expected }) => {
        const plain = pixel(Premultiplied.make({ order: ['r', 'g', 'b', 'a'] }), data).toPlain();
        assert.deepStrictEqual(
            deviations(
                plain.flatMap(({ coords, alpha }) => [...coords, Option.getOrThrow(Option.fromUndefinedOr(alpha))]),
                expected,
                1e-12,
            ),
            [],
        );
    });

    it('multiplies alpha back into the pixels it maps', () => {
        const premultiplied = pixel(Premultiplied.make({ order: ['a', 'b', 'g', 'r'] }), Uint8Array.of(128, 0, 32, 64));
        assert.deepStrictEqual([...premultiplied.map(spaces.sRGB, (plain) => ({ ...plain, alpha: 64 / 255 })).data], [64, 0, 16, 32]);
    });

    it.each([
        { name: 'straight pixels blue first', input: pixel(RGBA, Uint8Array.of(10, 20, 30, 40)), layout: { channels: Straight.make({ order: ['b', 'g', 'r', 'a'] }) }, expected: [30, 20, 10, 40] },
        { name: 'light that adds without covering, blue first', input: pixel(Premultiplied.make({ order: ['r', 'g', 'b', 'a'] }), Uint8Array.of(10, 20, 30, 0)), layout: { channels: Premultiplied.make({ order: ['b', 'g', 'r', 'a'] }) }, expected: [30, 20, 10, 0] },
        { name: 'straight pixels premultiplied', input: pixel(RGBA, Uint8Array.of(200, 100, 0, 51)), layout: { channels: Premultiplied.make({ order: ['r', 'g', 'b', 'a'] }) }, expected: [40, 20, 0, 51] },
        { name: 'opaque pixels with an opaque alpha', input: pixel(RGB, Uint8Array.of(10, 20, 30)), layout: { channels: RGBA }, expected: [10, 20, 30, 255] },
        { name: 'straight pixels without alpha', input: pixel(RGBA, Uint8Array.of(10, 20, 30, 40)), layout: { channels: RGB }, expected: [10, 20, 30] },
        { name: '8-bit samples in 16 bits', input: pixel(RGB, Uint8Array.of(0, 128, 255)), layout: { samples: 'Uint16Array' }, expected: [0, 32_896, 65_535] },
        { name: 'extended floats in 8 bits, clamped', input: pixel(RGB, Float32Array.of(-0.5, 0.5, 2)), layout: { samples: 'Uint8Array' }, expected: [0, 128, 255] },
    ] as const)('arranges $name', ({ input, layout, expected }) => {
        assert.deepStrictEqual([...input.arrange(layout).data], [...expected]);
    });

    it('returns to a canvas what it read from one, whatever it was arranged in', () => {
        const image = { width: 1, height: 1, data: Uint8ClampedArray.of(10, 20, 30, 255), colorSpace: 'display-p3' };
        const raster = Result.getOrThrow(Raster.fromImageData(image));
        assert.deepStrictEqual(raster.arrange({ channels: Premultiplied.make({ order: ['a', 'b', 'g', 'r'] }), samples: 'Float32Array' }).toImageData(), image);
    });

    it('converts sRGB red from its CSS Color 4 coordinates in Display P3', () => {
        const converted = pixel(RGB, Float32Array.of(0.917488, 0.200287, 0.138561), spaces.P3).to(spaces.sRGB);
        assert.strictEqual(converted.space, spaces.sRGB);
        assert.deepStrictEqual(deviations(converted.data, [1, 0, 0], 1e-3), []);
    });

    it.each([
        { name: 'no named color space', named: {}, expected: spaces.sRGB },
        { name: 'Display P3', named: { colorSpace: 'display-p3' }, expected: spaces.P3 },
    ])('reads ImageData of $name', ({ named, expected }) => {
        const { space, channels } = Result.getOrThrow(Raster.fromImageData({ width: 1, height: 1, data: Uint8ClampedArray.of(10, 20, 30, 255), ...named }));
        assert.strictEqual(space, expected);
        assert.deepStrictEqual(channels, RGBA);
    });

    it.each([
        { name: 'an unknown color space', input: { width: 1, height: 1, data: Uint8ClampedArray.of(1, 2, 3, 4), colorSpace: 'unknown-rgb' }, reason: 'Parse' },
        { name: 'fewer samples than its size holds', input: { width: 2, height: 2, data: Uint8ClampedArray.of(1, 2, 3, 4) }, reason: 'Codec' },
    ])('refuses ImageData of $name', ({ input, reason }) => {
        assert.strictEqual(Raster.fromImageData(input).pipe(Result.flip, Result.getOrThrow).reason._tag, reason);
    });
});
