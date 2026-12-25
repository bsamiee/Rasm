import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Aco } from '@rasm/color/formats/aco';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Result, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [OPERATIONS] ----------------------------------------------------------------------

const channels = ({ value }: Palette['swatches'][number]) => Palette.Swatch.fields.value.match(value, { Color: ({ color }) => color.coords, Cmyk: ({ c, m, y, k }) => [c, m, y, k], Gray: ({ gray }) => [gray] });

// --- [FIXTURES] ------------------------------------------------------------------------

const bigEndian = (words: readonly number[]) => Uint8Array.from(words.flatMap((word) => [word >> 8, word & 0xff]));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Aco, () => {
    it.each([
        { name: 'sRGB', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.85, 0.25, 0.15]) }, words: [0, 55_705, 16_384, 9830, 0] },
        { name: 'HSB', value: { _tag: 'Color', color: Color.of(spaces.HSV, [210, 80, 90]) }, words: [1, 38_229, 52_428, 58_982, 0] },
        { name: 'inverted CMYK', value: { _tag: 'Cmyk', c: 0.8, m: 0.1, y: 0, k: 0.2 }, words: [2, 13_107, 58_982, 65_535, 52_428] },
        { name: 'signed Lab', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, words: [7, 6250, 3425, 63_386, 0] },
        { name: 'gray', value: { _tag: 'Gray', gray: 0.5 }, words: [8, 5000, 0, 0, 0] },
    ] as const)('exchanges $name as Photoshop writes it', ({ value, words }) => {
        const swatch = Palette.Swatch.make({ name: 'A', value });
        const file = bigEndian([1, 1, ...words]);
        assert.deepStrictEqual(Schema.encodeSync(Aco({ named: false }))(Palette.make({ swatches: [swatch] })), file);
        const [decoded] = Schema.decodeSync(Aco())(file).swatches;
        assert.isDefined(decoded);
        assert.strictEqual(decoded.value._tag, value._tag);
        assert.deepStrictEqual(deviations(channels(decoded), channels(swatch), 0.003), []);
    });

    it('names its swatches in the second version of the file', () => {
        const orange = [0, 65_535, 32_768, 0, 0];
        const file = bigEndian([1, 1, ...orange, 2, 1, ...orange, 0, 2, 0x41, 0]);
        assert.deepStrictEqual(Schema.encodeSync(Aco())(Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) } })] })), file);
        assert.deepStrictEqual(
            [file, file.slice(14)].map((held) => Schema.decodeSync(Aco())(held).swatches.map(({ name }) => name)),
            [['A'], ['A']],
        );
    });

    it.each([
        { name: 'of no version', file: new Uint8Array(6) },
        { name: 'in a color model it cannot read', file: bigEndian([1, 1, 5, 0, 0, 0, 0]) },
    ])('refuses a file $name', ({ file }) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Aco())(file)));
    });
});
