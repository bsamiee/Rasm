import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Bitmap } from '@rasm/color/image/bitmap';
import { Lut } from '@rasm/color/image/lut';
import { spaces } from 'colorjs.io/fn';
import { Function, Result } from 'effect';
import { vi } from 'vitest';
import { deviations } from '#/deviations';

// --- [VALUES] --------------------------------------------------------------------------

const SIZE = 5;
const SRGB = { input: spaces.sRGB, output: spaces.sRGB };

// --- [OPERATIONS] ----------------------------------------------------------------------

const rowsOf = (text: string) =>
    text
        .split('\n')
        .filter((line) => /^-?\d/v.test(line))
        .map((line) => line.split(' ').map(Number));

// --- [FIXTURES] ------------------------------------------------------------------------

const halfGreen = ({ space, coords: [red, green, blue] }: Color) => Color.of(space, [red, (green ?? 0) / 2, blue]);

const HALF_GREEN = Lut.of(halfGreen, { ...SRGB, size: SIZE, dims: 3 }).pipe(Result.getOrThrow);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Lut, () => {
    it('applies its transform between lattice points and keeps alpha', () => {
        const { coords, alpha } = HALF_GREEN.apply(Color.of(spaces.sRGB, [0.8, 0.6, 0.2], 0.4));
        assert.deepStrictEqual(deviations([...coords, alpha], [0.8, 0.3, 0.2, 0.4], 1e-9), []);
    });

    it('applies its transform to every pixel of a raster', () => {
        const bitmap = Bitmap.make({ width: 2, height: 1, space: spaces.sRGB, channels: Bitmap.Channels.cases.Opaque.make({}), data: Uint8Array.of(200, 100, 50, 10, 250, 30) });
        assert.deepStrictEqual([...HALF_GREEN.apply(bitmap).data], [200, 50, 50, 10, 125, 30]);
    });

    it('lists its lattice with red changing fastest, as the Adobe cube format orders it', () => {
        const text = HALF_GREEN.toCube({ title: 'Half "Green"\nLUT_3D_SIZE 9' });
        assert.includeMembers(text.split('\n'), [`TITLE "Half 'Green' LUT_3D_SIZE 9"`, `LUT_3D_SIZE ${SIZE}`]);
        assert.deepStrictEqual(
            rowsOf(text),
            Array.from({ length: SIZE ** 3 }, (_, index) => [(index % SIZE) / 4, (Math.floor(index / SIZE) % SIZE) / 8, Math.floor(index / SIZE ** 2) / 4]),
        );
    });

    it('writes the table it measured, without running the transform again', () => {
        const transform = vi.fn<(color: Color) => Color>(halfGreen);
        const lut = Result.getOrThrow(Lut.of(transform, { ...SRGB, size: SIZE, dims: 3, shaper: true }));
        transform.mockClear();
        const back = Result.getOrThrow(Lut.fromCube(lut.toCube(), SRGB));
        assert.strictEqual(transform.mock.calls.length, 0);
        const color = Color.of(spaces.sRGB, [0.31, 0.77, 0.12]);
        assert.deepStrictEqual(deviations(back.apply(color).coords, lut.apply(color).coords, 1e-7), []);
    });

    it('samples a curve per channel where channels do not mix, and a cube where they do', () => {
        const toLinear = Result.getOrThrow(Lut.of(Function.identity, { input: spaces.sRGB, output: spaces.sRGB_Linear }));
        const toP3 = Result.getOrThrow(Lut.of(Function.identity, { input: spaces.sRGB, output: spaces.P3, size: SIZE }));
        assert.deepStrictEqual([toLinear.lattice.dims, toP3.lattice.dims], [1, 3]);
        assert.isBelow(Number(toLinear.deviation?.max), 1e-6);
        assert.isAbove(Number(toP3.deviation?.max), 1e-3);
        assert.deepStrictEqual(deviations(toLinear.apply(Color.of(spaces.sRGB, [0.5, 0.2, 1])).coords, [0.214041, 0.033105, 1], 1e-6), []);
    });

    it.each([
        { name: 'iridas_1d.cube', lines: ['LUT_1D_SIZE 5', 'DOMAIN_MIN -2.0 1.0 0.0', 'DOMAIN_MAX 2.0 2.0 1.0', '', '-1.0 -2.0 -3.0', ' 0.0  0.1  0.2', ' 0.4  0.5  0.6', ' 0.8  0.9  1.0', ' 1.0  2.1  3.2'], input: [1, 1.25, 0.875], expected: [0.8, 0.1, 2.1] },
        { name: 'iridas_3d.cube', lines: ['TITLE "A test 3D-LUT."', 'LUT_3D_SIZE 2', 'DOMAIN_MIN 0.0 1.0 0.0', 'DOMAIN_MAX 2.0 2.0 1.0', '', '0.0 0.0 0.0', '2.0 0.0 0.0', '0.0 2.0 0.0', '2.0 2.0 0.0', '0.0 0.0 2.0', '2.0 0.0 2.0', '0.0 2.0 2.0', '2.0 2.0 2.0'], input: [0.5, 1.25, 1], expected: [0.5, 0.5, 2] },
    ])('reads $name of the OpenColorIO test files and writes it back alike', ({ lines, input: [red = 0, green = 0, blue = 0], expected }) => {
        const lut = Result.getOrThrow(Lut.fromCube(lines.join('\r\n'), SRGB));
        const again = Result.getOrThrow(Lut.fromCube(lut.toCube(), SRGB));
        const color = Color.of(spaces.sRGB, [red, green, blue]);
        assert.deepStrictEqual(deviations([...lut.apply(color).coords, ...again.apply(color).coords], [...expected, ...expected], 1e-9), []);
    });

    it.each([
        { name: 'a key it does not know', lines: ['# graded', 'LUT_2D_SIZE 2'], says: 'line 2, LUT_2D_SIZE 2' },
        { name: 'a size that is no number', lines: ['LUT_3D_SIZE two'], says: 'line 1, LUT_3D_SIZE two' },
        { name: 'a row of two samples', lines: ['LUT_1D_SIZE 2', '0 0 0', '1 1'], says: 'line 3, 1 1' },
        { name: 'a missing row', lines: ['LUT_1D_SIZE 3', '0 0 0', '1 1 1'], says: 'line 3, 2 of 3 rows' },
        { name: 'no size', lines: ['0 0 0', '1 1 1'], says: 'line 2, 2 of 0 rows' },
    ])('refuses a file with $name and says where', ({ lines, says }) => {
        const { reason, subject } = Lut.fromCube(lines.join('\n'), SRGB).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([reason._tag, subject], ['Codec', says]);
    });
});
