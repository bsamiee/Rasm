import { assert, describe, it } from '@effect/vitest';
import { IconFont } from '@rasm/iconography/containers/icon-font';
import { Ink } from '@rasm/iconography/rendition/ink';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Option, Schema } from 'effect';
import { parse } from 'opentype.js';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CURRENT = Ink.Paint.cases.Current.make({});
const LIGHT = Schema.decodeSync(Theme)({ color: '#000000', parts: { accent: { fill: '#1a66e6' } } });
const SCHEMES = { light: LIGHT, dark: Schema.decodeSync(Theme)({ color: '#ffffff', parts: { accent: { fill: '#66b3ff' } } }) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const drawn = (...layers: readonly { readonly d: string; readonly paint: typeof Ink.Paint.Type; readonly opacity?: number }[]) =>
    Ink.make({ canvas: Box.make({ x: 0, y: 0, width: 24, height: 24 }), layers: layers.map(({ d, paint, opacity = 1 }) => Ink.Layer.cases.Fill.make({ region: Region.of(Schema.decodeSync(Path.Svg)(d)), paint, opacity })) });

const written = (...request: Parameters<typeof IconFont.build>) => IconFont.build(...request).pipe(Effect.map((font) => ({ ...font, file: parse(font.bytes.slice().buffer) })));

// --- [TESTS] ---------------------------------------------------------------------------

describe(IconFont, () => {
    const star = drawn({ d: 'M4 4H20V12H4Z', paint: CURRENT });
    const home = drawn({ d: 'M2 2H12V22H2Z', paint: CURRENT }, { d: 'M12 2H22V22H12Z', paint: Ink.Paint.cases.Part.make({ name: 'accent' }) });

    it.effect(
        'writes the same bytes for the same icons, dated to the epoch of the format',
        Effect.fnUntraced(function* () {
            const [first, second] = yield* Effect.all([written({ star }, { family: 'Icons', theme: LIGHT }), written({ star }, { family: 'Icons', theme: LIGHT })]);
            assert.deepStrictEqual(first.bytes, second.bytes);
            assert.deepStrictEqual([first.file.tables['head']?.['created'], first.file.tables['head']?.['modified']], [Date.UTC(1904, 0) / 1000, Date.UTC(1904, 0) / 1000]);
            assert.strictEqual(first.file.getEnglishName('fontFamily'), 'Icons');
        }),
    );

    it.effect(
        'reaches each glyph by its code point and by the ligature of its name',
        Effect.fnUntraced(function* () {
            const { file, glyphs } = yield* written({ home, star }, { family: 'Icons', theme: LIGHT, codepoints: { home: 0xe0_00, star: 0xf8_ff } });
            assert.deepStrictEqual(glyphs, { home: Option.some(0xe0_00), star: Option.some(0xf8_ff) });
            assert.deepStrictEqual(
                ['home', 'star'].map(
                    (name) =>
                        file.substitution.getLigatures('liga').find(
                            ({ sub }) =>
                                sub.join() ===
                                Array.fromIterable(name)
                                    .map((char) => file.charToGlyphIndex(char))
                                    .join(),
                        )?.by,
                ),
                ['\uE000', '\uF8FF'].map((char) => file.charToGlyphIndex(char)),
            );
        }),
    );

    it.effect(
        'draws a glyph upright on the baseline, its canvas one em wide',
        Effect.fnUntraced(function* () {
            const { file } = yield* written({ star }, { family: 'Icons', theme: LIGHT, codepoints: { star: 0xe0_00 } });
            const unit = file.unitsPerEm / 24;
            const { x1, y1, x2, y2 } = file.charToGlyph('\uE000').getBoundingBox();
            assert.deepStrictEqual([x1, y1, x2, y2], [4 * unit, 12 * unit, 20 * unit, 20 * unit]);
        }),
    );

    it.effect.each([
        { schemes: 'two schemes', theme: SCHEMES, names: ['light', 'dark'] as const, palettes: [[{ r: 0x1a, g: 0x66, b: 0xe6, a: 1 }], [{ r: 0x66, g: 0xb3, b: 0xff, a: 1 }]] },
        { schemes: 'one theme', theme: LIGHT, names: [], palettes: [[{ r: 0x1a, g: 0x66, b: 0xe6, a: 1 }]] },
    ])(
        'paints parts from a palette per scheme of $schemes, over the text color',
        Effect.fnUntraced(function* ({ theme, names, palettes }) {
            const font = yield* written({ home }, { family: 'Icons', theme, codepoints: { home: 0xe0_00 } });
            assert.deepStrictEqual(font.palettes, names);
            assert.deepStrictEqual(font.file.palettes.getAll('bgra'), palettes);
            assert.deepStrictEqual(
                font.file.layers.get(font.file.charToGlyphIndex('\uE000')).map(({ paletteIndex }) => paletteIndex),
                [0xff_ff, 0],
            );
        }),
    );

    it.effect(
        'holds no palette where every glyph takes the text color, and names one by up to 64 characters',
        Effect.fnUntraced(function* () {
            const font = yield* written({ ['a'.repeat(64)]: star }, { family: 'Icons', theme: SCHEMES });
            assert.deepStrictEqual(font.palettes, []);
            assert.deepStrictEqual(font.file.palettes.getAll('bgra'), []);
        }),
    );

    it.effect.each([
        { fault: 'an unnamed family', glyphs: { star }, family: '', codepoints: {}, reason: { _tag: 'Attribute', name: 'family', value: '' } },
        { fault: 'no glyphs', glyphs: {}, family: 'Icons', codepoints: {}, reason: { _tag: 'Missing', names: ['glyph'] } },
        { fault: 'a code point before the Private Use Area', glyphs: { star }, family: 'Icons', codepoints: { star: 0xdf_ff }, reason: { _tag: 'Attribute', name: 'codepoint', value: '57343' } },
        { fault: 'a code point after the Private Use Area', glyphs: { star }, family: 'Icons', codepoints: { star: 0xf9_00 }, reason: { _tag: 'Attribute', name: 'codepoint', value: '63744' } },
        { fault: 'one code point for two glyphs', glyphs: { home, star }, family: 'Icons', codepoints: { home: 0xe0_01, star: 0xe0_01 }, reason: { _tag: 'Conflict', key: '57345' } },
        { fault: 'a name longer than a ligature', glyphs: { ['a'.repeat(65)]: star }, family: 'Icons', codepoints: {}, reason: { _tag: 'Bounds', quantity: 'ligature components', received: 65, minimum: 1, maximum: 64 } },
        { fault: 'the text color at half opacity', glyphs: { star: drawn({ d: 'M4 4H20V12H4Z', paint: CURRENT, opacity: 0.5 }) }, family: 'Icons', codepoints: {}, reason: { _tag: 'Unsupported', format: 'otf', variant: 'opacity' } },
        { fault: 'a gradient', glyphs: { star: drawn({ d: 'M4 4H20V12H4Z', paint: Ink.Paint.cases.Server.make({ kind: 'linearGradient' }) }) }, family: 'Icons', codepoints: {}, reason: { _tag: 'Unsupported', format: 'otf', variant: 'linearGradient' } },
    ] as const)(
        'refuses $fault',
        Effect.fnUntraced(function* ({ glyphs, family, codepoints, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(IconFont.build(glyphs, { family, theme: LIGHT, codepoints }))).reason, reason);
        }),
    );
});
