import { assert, describe, it } from '@effect/vitest';
import { Ico } from '@rasm/iconography/containers/ico';
import { Effect } from 'effect';
import { decode, encode } from 'fast-png';

// --- [FIXTURES] ------------------------------------------------------------------------

const solid = (width: number) => encode({ width, height: width, channels: 4, data: new Uint8Array(4 * width ** 2).fill(0xff) });

const littleEndian = (...words: readonly number[]) => words.flatMap((word) => [word & 0xff, (word >>> 8) & 0xff, (word >>> 16) & 0xff, word >>> 24]);

const bitmap = ({ width, height, rawHeight = 2 * height, bpp, compression = 0, colors = 0 }: { readonly width: number; readonly height: number; readonly rawHeight?: number; readonly bpp: number; readonly compression?: number; readonly colors?: number }, ...body: readonly number[]) =>
    Uint8Array.from([0, 0, 1, 0, 1, 0, width, height, 0, 0, 1, 0, bpp, 0, ...littleEndian(40 + body.length, 22, 40, width, rawHeight), 1, 0, bpp, 0, ...littleEndian(compression, 0, 0, 0, colors, 0), ...body]);
const SMALL = solid(16);
const LARGE = solid(256);
const FILE = Uint8Array.from([0, 0, 1, 0, 2, 0, 16, 16, 0, 0, 1, 0, 32, 0, ...littleEndian(SMALL.length, 38), 0, 0, 0, 0, 1, 0, 32, 0, ...littleEndian(LARGE.length, 38 + SMALL.length), ...SMALL, ...LARGE]);
const RED_BLUE = [255, 0, 0, 255, 0, 0, 255, 255];
const PALETTE = [0, 0, 255, 0, 255, 0, 0, 0];

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ico, () => {
    it.effect(
        'writes PNG images behind a directory that states 256 pixels as zero, and reads them back in its order',
        Effect.fnUntraced(function* () {
            const ico = yield* Ico.decode(FILE);
            assert.deepStrictEqual(
                ico.images.map(({ width, height, bytes }) => ({ width, height, bytes })),
                [
                    { width: 16, height: 16, bytes: SMALL },
                    { width: 256, height: 256, bytes: LARGE },
                ],
            );
            assert.deepStrictEqual(ico.encode(), FILE);
        }),
    );

    it.effect(
        'keeps images of one size at two color depths, as icons for older displays hold',
        Effect.fnUntraced(function* () {
            const palette = encode({ width: 16, height: 16, channels: 1, depth: 4, data: new Uint8Array(8 * 16), palette: [[255, 0, 0]] });
            const file = Uint8Array.from([0, 0, 1, 0, 2, 0, 16, 16, 16, 0, 1, 0, 4, 0, ...littleEndian(palette.length, 38), 16, 16, 0, 0, 1, 0, 32, 0, ...littleEndian(SMALL.length, 38 + palette.length), ...palette, ...SMALL]);
            const ico = yield* Ico.decode(file);
            assert.deepStrictEqual(
                ico.images.map(({ width, bitCount, colorCount }) => [width, bitCount, colorCount]),
                [
                    [16, 4, 16],
                    [16, 32, 0],
                ],
            );
            assert.deepStrictEqual(ico.encode(), file);
        }),
    );

    it.effect.each([
        { form: '1-bit palette indexes', header: { width: 2, height: 1, bpp: 1, colors: 2 }, body: [...PALETTE, 0x40, 0, 0, 0, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '2-bit palette indexes', header: { width: 2, height: 1, bpp: 2, colors: 2 }, body: [...PALETTE, 0x10, 0, 0, 0, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '4-bit palette indexes', header: { width: 2, height: 1, bpp: 4, colors: 2 }, body: [...PALETTE, 0x01, 0, 0, 0, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '8-bit palette indexes', header: { width: 2, height: 1, bpp: 8, colors: 2 }, body: [...PALETTE, 0, 1, 0, 0, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '16-bit 5-5-5 colors', header: { width: 2, height: 1, bpp: 16 }, body: [0x00, 0x7c, 0x1f, 0x00, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '24-bit rows from the bottom up', header: { width: 1, height: 2, bpp: 24 }, body: [255, 0, 0, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '24-bit rows from the top down', header: { width: 1, height: 2, rawHeight: -4, bpp: 24 }, body: [0, 0, 255, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], pixels: RED_BLUE },
        { form: '24-bit colors the mask cuts out', header: { width: 1, height: 2, bpp: 24 }, body: [255, 0, 0, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0x80, 0, 0, 0], pixels: [255, 0, 0, 0, 0, 0, 255, 255] },
        { form: '32-bit colors with alpha', header: { width: 2, height: 1, bpp: 32 }, body: [0x30, 0x20, 0x10, 0x80, 0x60, 0x50, 0x40, 0xff, 0, 0, 0, 0], pixels: [0x10, 0x20, 0x30, 0x80, 0x40, 0x50, 0x60, 0xff] },
        { form: '32-bit colors without alpha, which the mask cuts out', header: { width: 2, height: 1, bpp: 32 }, body: [0x33, 0x22, 0x11, 0, 0x66, 0x55, 0x44, 0, 0x40, 0, 0, 0], pixels: [0x11, 0x22, 0x33, 0xff, 0x44, 0x55, 0x66, 0] },
    ])(
        'reads $form as RGBA pixels',
        Effect.fnUntraced(function* ({ header, body, pixels }) {
            const { images } = yield* Ico.decode(bitmap(header, ...body));
            assert.deepStrictEqual(
                images.map(({ width, height, bytes }) => [width, height, ...decode(bytes, { checkCrc: true }).data]),
                [[header.width, header.height, ...pixels]],
            );
        }),
    );

    it.effect.each([
        { fault: 'no images', file: Uint8Array.of(0, 0, 1, 0, 0, 0), reason: { _tag: 'Malformed', format: 'ico' } },
        { fault: 'an image past the end of the file', file: FILE.subarray(0, -1), reason: { _tag: 'Malformed', format: 'ico' } },
        { fault: 'a PNG image without its header', file: FILE.with(38 + 12, 0), reason: { _tag: 'Malformed', format: 'png' } },
        { fault: 'a compressed bitmap', file: bitmap({ width: 1, height: 1, bpp: 32, compression: 3 }, 0, 0, 0, 0, 0, 0, 0, 0), reason: { _tag: 'Unsupported', format: 'bmp', variant: 'compression 3' } },
        { fault: 'a bitmap of 12 bits per pixel', file: bitmap({ width: 1, height: 1, bpp: 12 }, 0, 0, 0, 0, 0, 0, 0, 0), reason: { _tag: 'Unsupported', format: 'bmp', variant: '12 bpp' } },
        { fault: 'a palette index past the palette', file: bitmap({ width: 1, height: 1, bpp: 8, colors: 1 }, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0), reason: { _tag: 'Malformed', format: 'bmp' } },
        { fault: 'a bitmap cut short', file: bitmap({ width: 1, height: 1, bpp: 32 }), reason: { _tag: 'Malformed', format: 'bmp' } },
    ] as const)(
        'refuses to read $fault',
        Effect.fnUntraced(function* ({ file, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(Ico.decode(file))).reason, reason);
        }),
    );
});
