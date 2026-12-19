import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Array, Option, Record } from 'effect';
import { Blob, Buffer, Face, Font, shape } from 'harfbuzzjs';
import { MathConstant } from 'harfbuzzjs/constants';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFace = (...font: Parameters<typeof syntheticFont>) => new Face(new Blob(syntheticFont(...font)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it('splits the legacy kern adjustment of -120 units across A and B only in that order', () => {
    const font = new Font(openFace({}, { tables: { kern: [0, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, -120] } }));
    const positions = Array.map(['AB', 'BA'], (text) => {
        const buffer = new Buffer();
        buffer.addText(text);
        buffer.guessSegmentProperties();
        shape(font, buffer);
        return buffer.getGlyphPositions();
    });
    assert.deepStrictEqual(positions, [
        [
            { xAdvance: 540, yAdvance: 0, xOffset: 0, yOffset: 0 },
            { xAdvance: 540, yAdvance: 0, xOffset: -60, yOffset: 0 },
        ],
        [
            { xAdvance: 600, yAdvance: 0, xOffset: 0, yOffset: 0 },
            { xAdvance: 600, yAdvance: 0, xOffset: 0, yOffset: 0 },
        ],
    ]);
});

it('lists AAT feat settings with the OpenType tags HarfBuzz enables each for, aalt for character alternatives and smcp for letter case small caps', () => {
    assert.deepStrictEqual(openFace({}, { tables: { feat: [1, 0, 3, 0, 0, 0, 1, 1, 0, 48, 0, 260, 3, 2, 0, 52, 0x80_00, 261, 17, 1, 0, 60, 0, 262, 2, 270, 0, 271, 3, 272, 1, 273] } }).aatFeatures(), [
        { type: 1, nameId: 260, selectors: [{ nameId: 270, enable: 2, disable: 3, featureTags: ['liga'] }], defaultIndex: undefined },
        {
            type: 3,
            nameId: 261,
            selectors: [
                { nameId: 271, enable: 0, disable: 0, featureTags: [] },
                { nameId: 272, enable: 3, disable: 0, featureTags: ['smcp'] },
            ],
            defaultIndex: 0,
        },
        { type: 17, nameId: 262, selectors: [{ nameId: 273, enable: 1, disable: 2, featureTags: ['aalt'] }], defaultIndex: undefined },
    ]);
});

it.each([
    { platform: 3, language: 0x04_09, expected: 'en' },
    { platform: 3, language: 0x04_01, expected: 'ar' },
    { platform: 3, language: 0x08_04, expected: 'zh-cn' },
    { platform: 3, language: 0xff_ff, expected: undefined },
    { platform: 1, language: 1, expected: 'fr' },
    { platform: 1, language: 151, expected: undefined },
    { platform: 0, language: 1, expected: 'ja-jp' },
    { platform: 0, language: 2, expected: undefined },
    { platform: 2, language: 0, expected: undefined },
])('reads name record language $language of platform $platform as $expected through HarfBuzz Windows, Macintosh, and ltag tables', ({ platform, language, expected }) => {
    assert.strictEqual(openFace({}, { tables: { ltag: [0, 1, 0, 0, 0, 2, 20, 5, 25, 5, 'fa-IR', 'ja-JP'] } }).getNameRecordLanguage(platform, language), expected);
});

it.each([
    { tables: { meta: [0, 1, 0, 0, 0, 40, 0, 2, 'dlng', 0, 40, 0, 4, 'slng', 0, 44, 0, 10, 'Latn', 'Latn, Arab'] }, tags: ['dlng', 'slng'], entries: [ENCODER.encode('Latn'), ENCODER.encode('Latn, Arab'), undefined] },
    { tables: {}, tags: [], entries: [undefined, undefined, undefined] },
])('lists meta entries $tags and reads the dlng, slng, and appl entries of each', ({ tables, tags, entries }) => {
    const face = openFace({}, { tables });
    assert.deepStrictEqual([face.metaTags(), ['dlng', 'slng', 'appl'].map((tag) => face.meta(tag))], [tags, entries]);
});

it.each([
    { tables: { MATH: [1, 0, 10, 0, 0, 70, 0, 0, 0, 0, 0, 250, ...Array.replicate(0, 100)] }, math: true, constants: [70, 500] },
    { tables: {}, math: false, constants: [0, 0] },
])('reads MATH script percent scale down and axis height at 2000 units per em as $constants', ({ tables, math, constants }) => {
    const font = new Font(openFace({}, { tables }));
    font.setScale(2000, 2000);
    assert.deepStrictEqual([font.face.hasMath(), [MathConstant.SCRIPT_PERCENT_SCALE_DOWN, MathConstant.AXIS_HEIGHT].map((constant) => font.mathConstant(constant))], [math, constants]);
});

it.each([ENCODER.encode('<svg xmlns="http://www.w3.org/2000/svg" id="glyph1"/>'), undefined])('reads only the SVG document of glyph 1, case %#', (bytes) => {
    const tables = Record.getSomes({ 'SVG ': Option.map(Option.fromUndefinedOr(bytes), (svg) => [0, 0, 10, 0, 0, 1, 1, 1, 0, 14, 0, svg.byteLength, svg]) });
    const face = openFace({}, { tables });
    assert.deepStrictEqual([face.hasColorSvg(), [0, 1, 2].map((glyph) => face.glyphSvg(glyph))], [bytes !== undefined, [undefined, bytes, undefined]]);
});

it('returns a copy of a table that edits to an earlier copy leave as written', () => {
    const face = openFace({}, { tables: { 'cvt ': [100, -100, 300] } });
    const earlier = face.referenceTable('cvt ');
    assert.isDefined(earlier);
    earlier.fill(0xff);
    assert.deepStrictEqual([face.referenceTable('cvt '), face.referenceTable('GDEF')], [Uint8Array.of(0x00, 0x64, 0xff, 0x9c, 0x01, 0x2c), undefined]);
});

it('returns code points in a copy that a later read of another face leaves as it was', () => {
    const first = openFace().collectUnicodes();
    const second = openFace({ glyphs: [0x78, 0x79, 0x7a].map((unicode) => ({ name: String.fromCodePoint(unicode), unicode, advance: 500, right: 400, top: 500 })) }).collectUnicodes();
    assert.deepStrictEqual([first, second], [Uint32Array.of(0x41, 0x42, 0xe9), Uint32Array.of(0x78, 0x79, 0x7a)]);
});
