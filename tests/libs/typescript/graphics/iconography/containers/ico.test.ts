import { assert, describe, it } from '@effect/vitest';
import { Ico } from '@rasm/iconography/containers/ico';
import { Effect } from 'effect';
import { decode, encode } from 'fast-png';

// --- [OPERATIONS] ----------------------------------------------------------------------

const solid = (width: number) => encode({ width, height: width, channels: 4, data: new Uint8Array(4 * width ** 2).fill(0xff) });

const littleEndian = (...words: readonly number[]) => words.flatMap((word) => [word & 0xff, (word >>> 8) & 0xff, (word >>> 16) & 0xff, word >>> 24]);

const bitmap = ({ width, height, rawHeight = 2 * height, bpp, compression = 0, colors = 0 }: { readonly width: number; readonly height: number; readonly rawHeight?: number; readonly bpp: number; readonly compression?: number; readonly colors?: number }, ...body: readonly number[]) =>
    Uint8Array.from([0, 0, 1, 0, 1, 0, width, height, 0, 0, 1, 0, bpp, 0, ...littleEndian(40 + body.length, 22, 40, width, rawHeight), 1, 0, bpp, 0, ...littleEndian(compression, 0, 0, 0, colors, 0), ...body]);

// --- [CONSTANTS] -----------------------------------------------------------------------

const SMALL = solid(16);
const LARGE = solid(256);
const FILE = Uint8Array.from([0, 0, 1, 0, 2, 0, 16, 16, 0, 0, 1, 0, 32, 0, ...littleEndian(SMALL.length, 38), 0, 0, 0, 0, 1, 0, 32, 0, ...littleEndian(LARGE.length, 38 + SMALL.length), ...SMALL, ...LARGE]);
const RED_BLUE = [255, 0, 0, 255, 0, 0, 255, 255];
const PALETTE = [0, 0, 255, 0, 255, 0, 0, 0];

// --- [TESTS] ---------------------------------------------------------------------------

describe('Ico', () => {
    it.effect(
        'writes PNG images behind a directory that states 256 pixels as zero',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* Ico.encode([SMALL, LARGE]), FILE);
        }),
    );

    it.effect(
        'reads each PNG image by its directory entry',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* Ico.decode(FILE), [
                { width: 16, height: 16, png: SMALL },
                { width: 256, height: 256, png: LARGE },
            ]);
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
            const images = yield* Ico.decode(bitmap(header, ...body));
            assert.deepStrictEqual(
                images.map(({ width, height, png }) => [width, height, ...decode(png, { checkCrc: true }).data]),
                [[header.width, header.height, ...pixels]],
            );
        }),
    );

    it.effect.each([
        { fault: 'no images', file: Uint8Array.of(0, 0, 1, 0, 0, 0), reason: { _tag: 'Malformed', format: 'ico' } },
        { fault: 'images that overlap', file: FILE.with(34, 38).with(35, 0), reason: { _tag: 'Malformed', format: 'ico' } },
        { fault: 'an entry of another size than its image', file: FILE.with(6, 17), reason: { _tag: 'Malformed', format: 'ico' } },
        { fault: 'a PNG image whose checksum fails', file: FILE.with(38 + 29, Number(FILE[38 + 29]) ^ 0xff), reason: { _tag: 'Malformed', format: 'png' } },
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

    it.effect.each([
        { fault: 'two images of one size', images: [SMALL, SMALL], reason: { _tag: 'Conflict', key: '16x16' } },
        { fault: 'an image above 256 pixels', images: [solid(300)], reason: { _tag: 'Bounds', quantity: 'width', received: 300, minimum: 1, maximum: 256 } },
    ] as const)(
        'refuses to write $fault',
        Effect.fnUntraced(function* ({ images, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(Ico.encode(images))).reason, reason);
        }),
    );
});
