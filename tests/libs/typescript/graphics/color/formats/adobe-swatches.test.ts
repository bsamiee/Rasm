import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdobeSwatches } from '@rasm/color/formats/adobe-swatches';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const palette = (swatch: Omit<Parameters<typeof Palette.Swatch.make>[0], 'name'>) => Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', ...swatch })] });

const bigEndian = (words: readonly number[]) => Uint8Array.from(words.flatMap((word) => [word >> 8, word & 0xff]));

const exchange = (blocks: number, ...words: readonly number[]) => bigEndian([0x41_53, 0x45_46, 1, 0, 0, blocks, ...words]);

const GRAY = [1, 0, 16, 2, 0x41, 0, 0x47_72, 0x61_79, 0x3f_00, 0, 2];

// --- [TESTS] ---------------------------------------------------------------------------

describe(AdobeSwatches, () => {
    it.each([
        { name: 'a spot sRGB color', swatch: { value: { _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) }, kind: 'spot' }, block: [1, 0, 24, 2, 0x41, 0, 0x52_47, 0x42_20, 0x3f_80, 0, 0x3f_00, 0, 0, 0, 1] },
        { name: 'a global Lab color', swatch: { value: { _tag: 'Color', color: Color.of(spaces.Lab, [50, 34.25, -21.5]) }, kind: 'global' }, block: [1, 0, 24, 2, 0x41, 0, 0x4c_41, 0x42_20, 0x3f_00, 0, 0x42_09, 0, 0xc1_ac, 0, 0] },
        { name: 'a process gray by its light', swatch: { value: { _tag: 'Gray', gray: 0.75 } }, block: [1, 0, 16, 2, 0x41, 0, 0x47_72, 0x61_79, 0x3f_40, 0, 2] },
    ] as const)('exchanges $name as Adobe writes it', ({ swatch, block }) => {
        assert.deepStrictEqual(Schema.encodeSync(AdobeSwatches())(palette(swatch)), exchange(1, ...block));
        assert.deepStrictEqual(Schema.decodeSync(AdobeSwatches())(exchange(1, ...block)), palette(swatch));
    });

    it.each([
        { name: 'sRGB', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.8, 0.2, 0]) }, words: [0, 52_428, 13_107, 0, 0] },
        { name: 'HSB', value: { _tag: 'Color', color: Color.of(spaces.HSV, [216, 80, 60]) }, words: [1, 39_321, 52_428, 39_321, 0] },
        { name: 'CMYK by its paper', value: { _tag: 'Cmyk', c: 0.8, m: 0.2, y: 0, k: 1 }, words: [2, 13_107, 52_428, 65_535, 0] },
        { name: 'signed Lab', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, words: [7, 6250, 3425, 63_386, 0] },
        { name: 'gray by its ink, which GIMP and SwatchBooker both read there,', value: { _tag: 'Gray', gray: 0.9 }, words: [8, 1000, 0, 0, 0] },
    ] as const)('exchanges $name as Photoshop writes it, with its name in the second version of the file', ({ value, words }) => {
        const unnamedFile = bigEndian([1, 1, ...words]);
        const namedFile = bigEndian([1, 1, ...words, 2, 1, ...words, 0, 2, 0x41, 0]);
        assert.deepStrictEqual(Schema.encodeSync(AdobeSwatches({ format: 'aco' }))(palette({ value })), namedFile);
        assert.deepStrictEqual(Schema.encodeSync(AdobeSwatches({ format: 'aco', hasNames: false }))(palette({ value })), unnamedFile);
        assert.deepStrictEqual(
            [namedFile, namedFile.slice(unnamedFile.length), unnamedFile].map((file) => Schema.decodeSync(AdobeSwatches())(file)),
            [palette({ value }), palette({ value }), Palette.make({ swatches: [{ name: '', value }] })],
        );
    });

    it.each([
        { name: 'a color without its kind', words: [1, 0, 14, 2, 0x41, 0, 0x47_72, 0x61_79, 0x3f_00, 0], expected: palette({ value: { _tag: 'Gray', gray: 0.5 } }) },
        { name: 'a gray in capitals', words: [1, 0, 16, 2, 0x41, 0, 0x47_52, 0x41_59, 0x3f_00, 0, 2], expected: palette({ value: { _tag: 'Gray', gray: 0.5 } }) },
        { name: 'a group without a name', words: [0xc0_01, 0, 0, 0xc0_02, 0, 0], expected: Palette.make({ groups: [{ name: '', swatches: [] }] }) },
    ])('reads $name, which writers besides Adobe leave', ({ words, expected }) => {
        assert.deepStrictEqual(Schema.decodeSync(AdobeSwatches())(exchange(expected.swatches.length + expected.groups.length * 2, ...words)), expected);
    });

    it.each([
        { name: 'an exchange file with bytes after its last block', file: [...exchange(1, ...GRAY), 0, 0x41], expected: ['A'] },
        { name: 'an exchange file whose group closes with a body', file: [...exchange(2, 0xc0_01, 0, 6, 2, 0x41, 0, 0xc0_02, 0, 2, 7)], expected: [] },
        { name: 'a color file of the first version with a byte after it, as the Focoltone library of Photoshop 5 has', file: [...bigEndian([1, 1, 0, 0, 0, 0, 0]), 0], expected: [''] },
        { name: 'the names of a color file whose first version holds a model it cannot read', file: [...bigEndian([1, 1, 3, 0, 0, 0, 0, 2, 1, 0, 0, 0, 0, 0, 0, 2, 0x41, 0])], expected: ['A'] },
        { name: 'a color file with a section of its own after the second version', file: [...bigEndian([2, 1, 0, 0, 0, 0, 0, 0, 2, 0x41, 0, 0x38_42, 0x49_4d]), 1], expected: ['A'] },
    ])('reads $name', ({ file, expected }) => {
        assert.deepStrictEqual(
            Schema.decodeSync(AdobeSwatches())(Uint8Array.from(file)).allSwatches.map(({ name }) => name),
            expected,
        );
    });

    it.each([
        { name: 'neither format', file: new Uint8Array(10), says: 'Expected Adobe Swatch Exchange file, or Adobe Color file of version 1 or 2\n  at [0]' },
        { name: 'a group closed and never opened', file: exchange(1, 0xc0_02, 0, 0), says: 'Expected swatch in RGB, Lab, CMYK or gray, or a group of them\n  at [12]' },
        { name: 'a group opened and never closed', file: exchange(2, ...GRAY, 0xc0_01, 0, 6, 2, 0x41, 0), says: 'Expected group that closes\n  at [34]' },
        { name: 'a group inside another', file: exchange(4, 0xc0_01, 0, 6, 2, 0x41, 0, 0xc0_01, 0, 6, 2, 0x42, 0, 0xc0_02, 0, 0, 0xc0_02, 0, 0), says: 'Expected swatch in RGB, Lab, CMYK or gray, or a group of them\n  at [24]' },
        { name: 'its last block cut', file: exchange(2, ...GRAY, ...GRAY.slice(0, -3)), says: 'Expected swatch in RGB, Lab, CMYK or gray, or a group of them\n  at [34]' },
        { name: 'its last block missing', file: exchange(2, ...GRAY), says: 'Expected swatch in RGB, Lab, CMYK or gray, or a group of them\n  at [34]' },
        { name: 'a group longer than the blocks it states', file: exchange(1, 0xc0_01, 0, 6, 2, 0x41, 0, 0xc0_02, 0, 0), says: 'Expected block count of 1, as the file states\n  at [8]' },
        { name: 'a color of a swatch book', file: bigEndian([1, 1, 3, 0, 0, 0, 0]), says: 'Expected swatch in RGB, HSB, Lab, CMYK or gray\n  at [4]' },
    ])('says what is wrong with a file of $name', ({ file, says }) => {
        assert.strictEqual(Schema.decodeResult(AdobeSwatches())(file).pipe(Result.flip, Result.getOrThrow).message, says);
    });
});
