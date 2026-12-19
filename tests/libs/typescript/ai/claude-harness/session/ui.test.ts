import { describe, expect, it } from '@effect/vitest';
import { Ui } from '@rasm/claude-harness/session/ui';
import { Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Ui, () => {
    it('encodes raster cells as little-endian row-major glyph and color triplets', () => {
        const grid = [
            [{ glyph: 'A' }, { glyph: 'B', foreground: 0x11_22_33 }, { glyph: 'C', background: 0x44_55_66 }],
            [{ glyph: 'D', foreground: 0x02_08_fe, background: 0xfa_45_07 }, { glyph: 'E' }, { glyph: 'F', foreground: 0 }],
        ];
        const raster = Ui.paint({ key: 'sample', columns: 3, rows: 2 }, (col, row) => Option.getOrThrow(Option.fromUndefinedOr(grid[row]?.[col])));

        expect(Uint8Array.fromBase64(raster.cells).toHex()).toBe('41000000000000010000000142000000332211000000000143000000000000016655440044000000fe0802000745fa00450000000000000100000001460000000000000000000001');
    });

    it('paints no cell for a negative size, and the whole cells of a fractional one', () => {
        const sizes = [Ui.paint({ key: 'negative', columns: -3, rows: 2.9 }, () => ({ glyph: 'X' })), Ui.paint({ key: 'fractional', columns: 2.7, rows: 1.4 }, () => ({ glyph: 'X' }))];

        expect(sizes.map(({ columns, rows, cells }) => [columns, rows, Uint8Array.fromBase64(cells).byteLength])).toStrictEqual([
            [0, 2, 0],
            [2, 1, 24],
        ]);
    });

    it.each([
        { glyph: '', point: 0x20 },
        { glyph: '😀', point: 0x1_f6_00 },
    ])('paints "$glyph" as code point $point in unset colors', ({ glyph, point }) => {
        const { cells } = Ui.paint({ key: 'glyph', columns: 1, rows: 1 }, () => ({ glyph }));
        const words = new DataView(Uint8Array.fromBase64(cells).buffer);

        expect([0, 4, 8].map((at) => words.getUint32(at, true))).toStrictEqual([point, 0x01_00_00_00, 0x01_00_00_00]);
    });
});
