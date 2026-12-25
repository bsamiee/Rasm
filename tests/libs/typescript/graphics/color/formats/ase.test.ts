import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Ase } from '@rasm/color/formats/ase';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Result, Schema } from 'effect';
import { studio } from '#/formats/palette.fixture';

// --- [FIXTURES] ------------------------------------------------------------------------

const swatch = (value: Palette['swatches'][number]['value'], kind: Palette['swatches'][number]['kind']) => Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value, kind })] });

const bigEndian = (words: readonly number[]) => Uint8Array.from(words.flatMap((word) => [word >> 8, word & 0xff]));

// --- [TESTS] ---------------------------------------------------------------------------

describe('Ase', () => {
    it.each([
        { name: 'a spot sRGB color', palette: swatch({ _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) }, 'spot'), block: [24, 2, 0x41, 0, 0x52_47, 0x42_20, 0x3f_80, 0, 0x3f_00, 0, 0, 0, 1] },
        { name: 'a process gray', palette: swatch({ _tag: 'Gray', gray: 0.5 }, 'process'), block: [16, 2, 0x41, 0, 0x47_72, 0x61_79, 0x3f_00, 0, 2] },
    ])('exchanges $name as Adobe writes it', ({ palette, block }) => {
        const file = bigEndian([0x41_53, 0x45_46, 1, 0, 0, 1, 1, 0, ...block]);
        assert.deepStrictEqual(Schema.encodeSync(Ase)(palette), file);
        assert.deepStrictEqual(Schema.decodeSync(Ase)(file), palette);
    });

    it('carries groups, names, kinds and every color model', () => {
        assert.deepStrictEqual(Schema.decodeSync(Ase)(Schema.encodeSync(Ase)(studio)).groups, studio.groups);
    });

    it.each([
        { name: 'without its signature', file: new Uint8Array(10) },
        { name: 'closing a group it never opened', file: bigEndian([0x41_53, 0x45_46, 1, 0, 0, 1, 0xc0_02, 0, 0]) },
        { name: 'opening a group it never closes', file: bigEndian([0x41_53, 0x45_46, 1, 0, 0, 1, 0xc0_01, 0, 6, 2, 0x41, 0]) },
        { name: 'cut inside a color', file: Schema.encodeSync(Ase)(studio).slice(0, -40) },
    ])('refuses a file $name', ({ file }) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Ase)(file)));
    });
});
