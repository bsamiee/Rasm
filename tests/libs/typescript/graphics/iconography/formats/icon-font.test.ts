import { assert, describe, it } from '@effect/vitest';
import { assertFailure } from '@effect/vitest/utils';
import { iconFont } from '@rasm/iconography/formats/icon-font';
import { Ink } from '@rasm/iconography/rendering/ink';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Result, Schema, Struct } from 'effect';
import { parse } from 'opentype.js';

// --- [FIXTURES] ------------------------------------------------------------------------

const ADAPTIVE = Schema.decodeSync(IconTheme)({ color: { light: '#000000', dark: '#ffffff' }, parts: { accent: { fill: { light: '#1a66e6', dark: '#66b3ff' } } } });
const CURRENT = Ink.Paint.cases.Current.make({});
const LIGHT = Schema.decodeSync(IconTheme)({ color: '#000000', parts: { accent: { fill: '#1a66e6' } } });

const inkOf = (...layers: readonly { readonly d: string; readonly paint: typeof Ink.Paint.Type; readonly opacity?: number }[]) =>
    Ink.make({ canvas: Box.make({ x: 0, y: 0, width: 24, height: 24 }), layers: layers.map(({ d, paint, opacity = 1 }) => Ink.Layer.cases.Fill.make({ region: Region.of(Schema.decodeSync(Path.Svg)(d)), paint, opacity })) });

const writeFont = (...request: Parameters<typeof iconFont>) => Result.getOrThrow(Result.map(iconFont(...request), (font) => ({ ...font, file: parse(font.bytes.slice().buffer) })));

// --- [TESTS] ---------------------------------------------------------------------------

describe('iconFont', () => {
    const home = inkOf({ d: 'M2 2H12V22H2Z', paint: CURRENT }, { d: 'M12 2H22V22H12Z', paint: Ink.Paint.cases.Part.make({ name: 'accent' }) });
    const star = inkOf({ d: 'M4 4H20V12H4Z', paint: CURRENT });

    it('writes the same bytes for the same icons, dated to the epoch of the format', () => {
        const first = writeFont({ star }, { family: 'Icons', theme: LIGHT });
        const second = writeFont({ star }, { family: 'Icons', theme: LIGHT });
        assert.deepStrictEqual(first.bytes, second.bytes);
        assert.deepStrictEqual([first.file.tables['head']?.['created'], first.file.tables['head']?.['modified']], [Date.UTC(1904, 0) / 1000, Date.UTC(1904, 0) / 1000]);
        assert.strictEqual(first.file.getEnglishName('fontFamily'), 'Icons');
    });

    it('reaches each glyph by its code point and by the ligature of its name', () => {
        const { file, codepoints } = writeFont({ home, star }, { family: 'Icons', theme: LIGHT, codepoints: { home: 0xe0_00, star: 0xf8_ff } });
        assert.deepStrictEqual(codepoints, { home: 0xe0_00, star: 0xf8_ff });
        assert.sameDeepMembers(file.substitution.getLigatures('liga'), [
            { sub: [...'home'].map((char) => file.charToGlyphIndex(char)), by: file.charToGlyphIndex('\uE000') },
            { sub: [...'star'].map((char) => file.charToGlyphIndex(char)), by: file.charToGlyphIndex('\uF8FF') },
        ]);
    });

    it('draws a glyph upright on the baseline, its canvas one em wide', () => {
        const { file } = writeFont({ star }, { family: 'Icons', theme: LIGHT, codepoints: { star: 0xe0_00 } });
        const unit = file.unitsPerEm / 24;
        const { x1, y1, x2, y2 } = file.charToGlyph('\uE000').getBoundingBox();
        assert.deepStrictEqual([x1, y1, x2, y2], [4 * unit, 12 * unit, 20 * unit, 20 * unit]);
    });

    it.each([
        { schemes: 'a theme of two modes', theme: ADAPTIVE, modes: ['light', 'dark'], palettes: [[{ r: 0x1a, g: 0x66, b: 0xe6, a: 1 }], [{ r: 0x66, g: 0xb3, b: 0xff, a: 1 }]] },
        { schemes: 'a theme of one mode', theme: LIGHT, modes: ['light'], palettes: [[{ r: 0x1a, g: 0x66, b: 0xe6, a: 1 }]] },
    ])('paints parts from a palette per mode of $schemes, over the text color, and names the mode of each', ({ theme, modes, palettes }) => {
        const font = writeFont({ home }, { family: 'Icons', theme, codepoints: { home: 0xe0_00 } });
        assert.deepStrictEqual([font.paletteModes, font.file.palettes.getAll('bgra')], [modes, palettes]);
        assert.deepStrictEqual(
            font.file.layers.get(font.file.charToGlyphIndex('\uE000')).map(({ paletteIndex }) => paletteIndex),
            [0xff_ff, 0],
        );
    });

    it('holds no palette where every glyph takes the text color, and names one by up to 64 characters', () => {
        const name = 'ab'.repeat(32);
        const font = writeFont({ [name]: star }, { family: 'Icons', theme: ADAPTIVE });
        assert.deepStrictEqual([font.paletteModes, font.file.palettes.getAll('bgra')], [[], []]);
        assert.deepStrictEqual(
            font.file.substitution.getLigatures('liga').map(({ sub }) => sub),
            [[...name].map((char) => font.file.charToGlyphIndex(char))],
        );
    });

    it.each([
        { fault: 'an unnamed family', glyphs: { star }, family: '', codepoints: {}, reason: { _tag: 'Attribute', name: 'family', value: '' } },
        { fault: 'no glyphs', glyphs: {}, family: 'Icons', codepoints: {}, reason: { _tag: 'Missing', names: ['glyph'] } },
        { fault: 'a code point before the Private Use Area', glyphs: { star }, family: 'Icons', codepoints: { star: 0xdf_ff }, reason: { _tag: 'Attribute', name: 'codepoint', value: '57343' } },
        { fault: 'a code point after the Private Use Area', glyphs: { star }, family: 'Icons', codepoints: { star: 0xf9_00 }, reason: { _tag: 'Attribute', name: 'codepoint', value: '63744' } },
        { fault: 'one code point for two glyphs', glyphs: { home, star }, family: 'Icons', codepoints: { home: 0xe0_01, star: 0xe0_01 }, reason: { _tag: 'Conflict', key: '57345' } },
        { fault: 'a name longer than a ligature', glyphs: { ['a'.repeat(65)]: star }, family: 'Icons', codepoints: {}, reason: { _tag: 'Bounds', quantity: 'ligature components', received: 65, minimum: 1, maximum: 64 } },
        { fault: 'the text color at half opacity', glyphs: { star: inkOf({ d: 'M4 4H20V12H4Z', paint: CURRENT, opacity: 0.5 }) }, family: 'Icons', codepoints: {}, reason: { _tag: 'Unsupported', format: 'otf', variant: 'opacity' } },
        { fault: 'a gradient', glyphs: { star: inkOf({ d: 'M4 4H20V12H4Z', paint: Ink.Paint.cases.Server.make({ kind: 'linearGradient' }) }) }, family: 'Icons', codepoints: {}, reason: { _tag: 'Unsupported', format: 'otf', variant: 'linearGradient' } },
    ] as const)('refuses $fault', ({ glyphs, family, codepoints, reason }) => {
        assertFailure(Result.mapError(iconFont(glyphs, { family, theme: LIGHT, codepoints }), Struct.get('reason')), reason);
    });
});
