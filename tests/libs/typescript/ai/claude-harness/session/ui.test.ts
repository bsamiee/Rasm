import { Buffer } from 'node:buffer';
import { describe, expect, it } from '@effect/vitest';
import { Ui } from '@rasm/claude-harness/session/ui';
import { Array, Option } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ui, () => {
    it('encodes raster cells as little-endian row-major glyph and color triplets', () => {
        const cells = [{ glyph: 'A' }, { glyph: 'B', foreground: 0x11_22_33 }, { glyph: 'C', background: 0x44_55_66 }, { glyph: 'D', foreground: 0x11_22_33, background: 0x44_55_66 }];
        const raster = Ui.paint({ key: 'sample', columns: 2, rows: 2 }, (col, row) => Option.getOrThrow(Array.get(cells, row * 2 + col)));
        const view = Buffer.from(raster.cells, 'base64');

        expect(view.toString('hex')).toBe('410000000000000100000001420000003322110000000001430000000000000166554400440000003322110066554400');
    });
});
