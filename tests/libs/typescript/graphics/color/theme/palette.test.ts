import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Raster } from '@rasm/color/image/raster';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Formatter, Result } from 'effect';
import { deviations } from '#/deviations';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PALETTE = Palette.make({
    name: 'Studio',
    groups: [
        Palette.Group.make({
            name: 'Brand — فارسی 🎨',
            swatches: [Palette.Swatch.make({ name: 'Primary 红', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.75, 0.25, 0.5]) }, kind: 'global' }), Palette.Swatch.make({ name: 'Warm 太陽', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, kind: 'spot' })],
        }),
        Palette.Group.make({ name: 'Print', swatches: [Palette.Swatch.make({ name: 'Process Cyan', value: { _tag: 'Cmyk', c: 0.75, m: 0.125, y: 0, k: 0.25 } }), Palette.Swatch.make({ name: 'Neutral', value: { _tag: 'Gray', gray: 0.5 } })] }),
    ],
});

const ORANGE = Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) }, kind: 'spot' })] });

// --- [OPERATIONS] ----------------------------------------------------------------------

const bigEndian = (words: readonly number[]) => Uint8Array.from(words.flatMap((word) => [word >> 8, word & 0xff]));

const channels = ({ value }: Palette['swatches'][number]) => Palette.Swatch.fields.value.match(value, { Color: ({ color }) => color.coords, Cmyk: ({ c, m, y, k }) => [c, m, y, k], Gray: ({ gray }) => [gray] });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Palette, () => {
    it.each([
        { name: 'a spot sRGB color', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [1, 0.5, 0]) }, kind: 'spot', block: [24, 2, 0x41, 0, 0x52_47, 0x42_20, 0x3f_80, 0, 0x3f_00, 0, 0, 0, 1] },
        { name: 'a process gray', value: { _tag: 'Gray', gray: 0.5 }, kind: 'process', block: [16, 2, 0x41, 0, 0x47_72, 0x61_79, 0x3f_00, 0, 2] },
    ] as const)('exchanges $name as Adobe writes it in an ASE file', ({ value, kind, block }) => {
        const palette = Palette.make({ swatches: [Palette.Swatch.make({ name: 'A', value, kind })] });
        const file = bigEndian([0x41_53, 0x45_46, 1, 0, 0, 1, 1, 0, ...block]);
        assert.deepStrictEqual(Result.getOrThrow(palette.toAse()), file);
        assert.deepStrictEqual(Result.getOrThrow(Palette.fromAse(file)), palette);
    });

    it('carries groups, names, kinds, and every color model through ASE', () => {
        assert.deepStrictEqual(PALETTE.toAse().pipe(Result.flatMap(Palette.fromAse), Result.getOrThrow).groups, PALETTE.groups);
    });

    it.each([
        { name: 'sRGB', value: { _tag: 'Color', color: Color.of(spaces.sRGB, [0.85, 0.25, 0.15]) }, words: [0, 55_705, 16_384, 9830, 0] },
        { name: 'HSB', value: { _tag: 'Color', color: Color.of(spaces.HSV, [210, 80, 90]) }, words: [1, 38_229, 52_428, 58_982, 0] },
        { name: 'inverted CMYK', value: { _tag: 'Cmyk', c: 0.8, m: 0.1, y: 0, k: 0.2 }, words: [2, 13_107, 58_982, 65_535, 52_428] },
        { name: 'signed Lab', value: { _tag: 'Color', color: Color.of(spaces.Lab, [62.5, 34.25, -21.5]) }, words: [7, 6250, 3425, 63_386, 0] },
        { name: 'gray', value: { _tag: 'Gray', gray: 0.5 }, words: [8, 5000, 0, 0, 0] },
    ] as const)('exchanges $name as Photoshop writes it in an ACO file', ({ value, words }) => {
        const swatch = Palette.Swatch.make({ name: 'A', value });
        const file = bigEndian([1, 1, ...words]);
        assert.deepStrictEqual(Result.getOrThrow(Palette.make({ swatches: [swatch] }).toAco(1)), file);
        const [decoded] = Result.getOrThrow(Palette.fromAco(file)).swatches;
        assert.isDefined(decoded);
        assert.strictEqual(decoded.value._tag, value._tag);
        assert.deepStrictEqual(deviations(channels(decoded), channels(swatch), 0.003), []);
    });

    it('names its swatches in the second version of an ACO file', () => {
        const orange = [0, 65_535, 32_768, 0, 0];
        const file = bigEndian([1, 1, ...orange, 2, 1, ...orange, 0, 2, 0x41, 0]);
        assert.deepStrictEqual(Result.getOrThrow(ORANGE.toAco()), file);
        assert.deepStrictEqual(
            Result.getOrThrow(Palette.fromAco(file)).swatches.map(({ name }) => name),
            ['A'],
        );
    });

    it('writes DTCG color tokens', () => {
        assert.deepStrictEqual(Result.getOrThrow(ORANGE.toDtcg()), '{"A":{"$type":"color","$value":{"colorSpace":"srgb","components":[1,0.5,0],"hex":"#ff8000"}}}');
    });

    it('keeps kinds and device colors in DTCG under an extension key', () => {
        const extensionKey = 'com.example.swatch';
        const decoded = PALETTE.toDtcg({ extensionKey }).pipe(
            Result.flatMap((json) => Palette.fromDtcg(json, extensionKey)),
            Result.getOrThrow,
        );
        assert.deepStrictEqual(decoded, PALETTE);
    });

    it('resolves a DTCG alias to the color it names, through its inherited type', () => {
        const value = { _tag: 'Color', color: Color.of(spaces.sRGB, [0.2, 0.4, 0.8]) } as const;
        const aliased = Palette.fromDtcg(Formatter.formatJson({ $type: 'color', base: { $value: { colorSpace: 'srgb', components: [0.2, 0.4, 0.8] } }, link: { $value: '{base}' } }));
        assert.deepStrictEqual(Result.getOrThrow(aliased).swatches, [Palette.Swatch.make({ name: 'base', value }), Palette.Swatch.make({ name: 'link', value })]);
    });

    it.each([
        { name: 'an ASE file without its signature', subject: 'ase', run: () => Palette.fromAse(new Uint8Array(10)) },
        { name: 'an ASE group closed before it opens', subject: 'ase', run: () => Palette.fromAse(bigEndian([0x41_53, 0x45_46, 1, 0, 0, 1, 0xc0_02, 0, 0])) },
        { name: 'an ACO file of no version', subject: 'aco', run: () => Palette.fromAco(new Uint8Array(6)) },
        { name: 'text that is not JSON', subject: 'dtcg', run: () => Palette.fromDtcg('{ not valid json') },
        { name: 'DTCG aliases in a cycle', subject: 'a', run: () => Palette.fromDtcg(Formatter.formatJson({ $type: 'color', a: { $value: '{b}' }, b: { $value: '{a}' } })) },
    ])('refuses to read $name', ({ subject, run }) => {
        const error = run().pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject], ['Codec', subject]);
    });

    it.each([
        { name: 'a reserved name', swatches: [Palette.Swatch.make({ name: '$reserved', value: { _tag: 'Gray', gray: 0.5 } })] },
        { name: 'one name twice', swatches: [...ORANGE.swatches, ...ORANGE.swatches] },
    ])('refuses to write swatches of $name as DTCG', ({ swatches }) => {
        assert.strictEqual(Palette.make({ swatches }).toDtcg().pipe(Result.flip, Result.getOrThrow).reason._tag, 'Codec');
    });

    it.each([
        { rule: Palette.Harmony.cases.Complementary.make({}), hues: [60, 240] },
        { rule: Palette.Harmony.cases.Triadic.make({}), hues: [60, 180, 300] },
        { rule: Palette.Harmony.cases.Analogous.make({ angle: 30 }), hues: [30, 60, 90] },
        { rule: Palette.Harmony.cases.SplitComplementary.make({ angle: 30 }), hues: [60, 210, 270] },
    ])('turns the hue of a seed alone for $rule._tag harmony', ({ rule, hues }) => {
        const { swatches } = Palette.fromHarmony(Color.of(spaces.OKLCH, [0.6, 0.05, 60]), rule);
        assert.deepStrictEqual(
            deviations(
                swatches.flatMap(channels),
                hues.flatMap((hue) => [0.6, 0.05, hue]),
                1e-4,
            ),
            [],
        );
    });

    it('extracts the colors of an image from the most common', () => {
        const pixels = Uint8Array.of(20, 40, 220, 220, 20, 20, 220, 20, 20, 220, 20, 20);
        const { dominant, palette } = Result.getOrThrow(Palette.fromPixels(Raster.make({ width: 2, height: 2, space: spaces.sRGB, channels: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }), data: pixels }), { count: 3 }));
        assert.strictEqual(dominant.toHex(), '#dc1414');
        assert.deepStrictEqual(
            palette.swatches.map(({ name }) => name),
            ['#dc1414', '#1428dc'],
        );
    });

    it('refuses an image without a visible pixel', () => {
        const transparent = Raster.make({ width: 1, height: 1, space: spaces.sRGB, channels: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }), data: Uint8Array.of(100, 100, 100, 0) });
        assert.deepStrictEqual(Palette.fromPixels(transparent, { count: 2 }).pipe(Result.flip, Result.getOrThrow).reason, { _tag: 'Range', expected: 1, received: 0 });
    });
});
