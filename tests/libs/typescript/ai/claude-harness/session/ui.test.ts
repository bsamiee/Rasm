import { Buffer } from 'node:buffer';
import { describe, expect, it } from '@effect/vitest';
import { Ui } from '@rasm/claude-harness/session/ui';
import { Array, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Ui, () => {
    it('encodes raster cells as little-endian row-major glyph and color triplets', () => {
        const cells = [{ glyph: 'A' }, { glyph: 'B', foreground: 0x11_22_33 }, { glyph: 'C', background: 0x44_55_66 }, { glyph: 'D', foreground: 0x11_22_33, background: 0x44_55_66 }];
        const raster = Ui.paint({ key: 'sample', columns: 2, rows: 2 }, (col, row) => Option.getOrThrow(Array.get(cells, row * 2 + col)));
        const view = Buffer.from(raster.cells, 'base64');

        expect(view.toString('hex')).toBe('410000000000000100000001420000003322110000000001430000000000000166554400440000003322110066554400');
    });

    it('paints no cell for a negative size, and the whole cells of a fractional one', () => {
        const sizes = [Ui.paint({ key: 'negative', columns: -3, rows: 2.9 }, () => ({ glyph: 'X' })), Ui.paint({ key: 'fractional', columns: 2.7, rows: 1.4 }, () => ({ glyph: 'X' }))];

        expect(sizes.map(({ columns, rows, cells }) => [columns, rows, Buffer.from(cells, 'base64').byteLength])).toStrictEqual([
            [0, 2, 0],
            [2, 1, 24],
        ]);
    });

    it.each([
        { glyph: '', point: 0x20 },
        { glyph: '😀', point: 0x1_f6_00 },
    ])('paints "$glyph" as code point $point in unset colors', ({ glyph, point }) => {
        const { cells } = Ui.paint({ key: 'glyph', columns: 1, rows: 1 }, () => ({ glyph }));
        const bytes = Buffer.from(cells, 'base64');

        expect([0, 4, 8].map((at) => bytes.readUInt32LE(at))).toStrictEqual([point, 0x01_00_00_00, 0x01_00_00_00]);
    });
});
