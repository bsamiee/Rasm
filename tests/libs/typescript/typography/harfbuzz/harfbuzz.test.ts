import { assert, it } from '@effect/vitest';
import { Blob } from '@rasm/harfbuzz/blob';
import { Buffer, Direction } from '@rasm/harfbuzz/buffer';
import { Face } from '@rasm/harfbuzz/face';
import { Feature } from '@rasm/harfbuzz/feature';
import { Font } from '@rasm/harfbuzz/font';
import { GlyphClass, MathConstant } from '@rasm/harfbuzz/types';
import { sampleFont } from '@rasm/testing/sample-font';
import { Array, Option, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ENCODER = new TextEncoder();

// --- [FIXTURES] ------------------------------------------------------------------------

const layoutTable = ({ required = 0xff_ff, features }: { readonly required?: number; readonly features: readonly { readonly tag: string; readonly params?: readonly number[] }[] }) => {
    const [, records] = Array.mapAccum(features, 2 + features.length * 6, (offset, { tag, params = [] }) => [offset + 4 + params.length * 2, [tag, offset]] as const);
    return [1, 0, 10, 28 + features.length * 2, 0, 1, 'DFLT', 8, 4, 0, 0, required, features.length, ...features.keys(), features.length, ...records.flat(), ...features.flatMap(({ params = [] }) => [params.length === 0 ? 0 : 4, 0, ...params])];
};

const openFace = (font?: Parameters<typeof sampleFont>[0]) => new Face(new Blob(sampleFont(font)));

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps bytes and code points read from a face as they were once its memory has moved', () => {
    const face = openFace({ tables: { 'cvt ': [100, -100, 300] } });
    const read = () => [face.referenceTable('cvt '), face.collectUnicodes()];
    const before = read();
    const largeBlob = new Blob(new Uint8Array(2 ** 25));
    assert.isAbove(largeBlob.ptr, 0);
    assert.deepStrictEqual([before, read(), face.referenceTable('GDEF')], [...Array.replicate([Uint8Array.of(0x00, 0x64, 0xff, 0x9c, 0x01, 0x2c), Uint32Array.of(0x41, 0x42, 0xe9)], 2), undefined]);
});

it.each([
    { source: 'no script', script: 'Latn', language: undefined, expected: { ascender: 800, descender: -200, lineGap: 0 } },
    { source: 'its script', script: 'Arab', language: 'fa', expected: { ascender: 900, descender: -300, lineGap: 0 } },
    { source: 'its language', script: 'Arab', language: 'ur', expected: { ascender: 1100, descender: -700, lineGap: 0 } },
])('takes line extents of $script in $language from the BASE record of $source, else from the font', ({ script, language, expected }) => {
    const minMax = (min: number, max: number) => [6, 10, 0, 1, min, 1, max];
    const font = new Font(openFace({ tables: { BASE: [1, 0, 8, 0, 0, 4, 1, 'arab', 8, 0, 12, 1, 'URD ', 26, ...minMax(-300, 900), ...minMax(-700, 1100)] } }));
    assert.deepStrictEqual(font.extents(Direction.LTR, script, language), expected);
});

it.each([
    { params: [100, 3, 300, 80, 139], expected: { designSize: 10, subfamily: { id: 3, nameId: 300, rangeStart: 8, rangeEnd: 13.9 } } },
    { params: [120, 0, 0, 0, 0], expected: { designSize: 12, subfamily: undefined } },
    { params: undefined, expected: undefined },
])('reads size parameters $params, tenths of a point in the font, as $expected', ({ params, expected }) => {
    const tables = Record.getSomes({ GPOS: Option.map(Option.fromUndefinedOr(params), (words) => layoutTable({ features: [{ tag: 'size', params: words }] })) });
    assert.deepStrictEqual(openFace({ tables }).opticalSize(), expected);
});

it.each([
    { required: 1, expected: { index: 1, tag: 'rclt' } },
    { required: 0xff_ff, expected: undefined },
])('names feature $required, which a language system always applies, as $expected', ({ required, expected }) => {
    assert.deepStrictEqual(openFace({ tables: { GSUB: layoutTable({ required, features: ['liga', 'rclt'].map((tag) => ({ tag })) }) } }).requiredFeature('GSUB', 0, 0xff_ff), expected);
});

it.each([
    { settings: [], expected: ['liga', 'rclt'] },
    { settings: ['smcp'], expected: ['liga', 'rclt', 'smcp'] },
    { settings: ['-liga', 'smcp'], expected: ['rclt', 'smcp'] },
])('lists features of the font that shaping with $settings enables as $expected', ({ settings, expected }) => {
    const tags = ['liga', 'rclt', 'smcp'];
    const buffer = new Buffer();
    buffer.addText('AB');
    buffer.guessSegmentProperties();
    const enabled = new Font(openFace({ tables: { GSUB: layoutTable({ features: tags.map((tag) => ({ tag })) }) } })).enabledFeatures(buffer, Array.getSomes(settings.map((setting) => Option.fromUndefinedOr(Feature.fromString(setting)))));
    assert.deepStrictEqual(Array.intersection(enabled, tags), expected);
});

it.each([
    { classes: [12, 0, 0, 0, 1, 1, 1, 3], expected: [true, 'MARK'] },
    { classes: [0, 0, 0, 0], expected: [false, 'UNCLASSIFIED'] },
] as const)('tells a GDEF table with glyph classes from one without, case %#', ({ classes, expected }) => {
    const face = openFace({ tables: { GDEF: [1, 0, ...classes] } });
    assert.deepStrictEqual([face.hasGlyphClasses(), face.getGlyphClass(1)], [expected[0], GlyphClass[expected[1]]]);
});

it('lists AAT feat settings with the OpenType tags HarfBuzz enables each for, aalt for character alternatives and smcp for letter case small caps', () => {
    assert.deepStrictEqual(openFace({ tables: { feat: [1, 0, 3, 0, 0, 0, 1, 1, 0, 48, 0, 260, 3, 2, 0, 52, 0x80_00, 261, 17, 1, 0, 60, 0, 262, 2, 270, 0, 271, 3, 272, 1, 273] } }).aatFeatures(), [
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
    assert.strictEqual(openFace({ tables: { ltag: [0, 1, 0, 0, 0, 2, 20, 5, 25, 5, 'fa-IR', 'ja-JP'] } }).getNameRecordLanguage(platform, language), expected);
});

it.each([
    { tables: { meta: [0, 1, 0, 0, 0, 40, 0, 2, 'dlng', 0, 40, 0, 4, 'slng', 0, 44, 0, 10, 'Latn', 'Latn, Arab'] }, tags: ['dlng', 'slng'], entries: [ENCODER.encode('Latn'), ENCODER.encode('Latn, Arab'), undefined] },
    { tables: {}, tags: [], entries: [undefined, undefined, undefined] },
])('lists meta entries $tags and reads the dlng, slng, and appl entries of each', ({ tables, tags, entries }) => {
    const face = openFace({ tables });
    assert.deepStrictEqual([face.metaTags(), ['dlng', 'slng', 'appl'].map((tag) => face.meta(tag))], [tags, entries]);
});

it.each([
    { tables: { MATH: [1, 0, 10, 0, 0, 70, 0, 0, 0, 0, 0, 250, ...Array.replicate(0, 100)] }, math: true, constants: [70, 500] },
    { tables: {}, math: false, constants: [0, 0] },
])('reads MATH script percent scale down and axis height at 2000 units per em as $constants', ({ tables, math, constants }) => {
    const font = new Font(openFace({ tables }));
    font.setScale(2000, 2000);
    assert.deepStrictEqual([font.face.hasMath(), [MathConstant.SCRIPT_PERCENT_SCALE_DOWN, MathConstant.AXIS_HEIGHT].map((constant) => font.mathConstant(constant))], [math, constants]);
});

it.each([ENCODER.encode('<svg xmlns="http://www.w3.org/2000/svg" id="glyph1"/>'), undefined])('reads only the SVG document of glyph 1, case %#', (bytes) => {
    const tables = Record.getSomes({ 'SVG ': Option.map(Option.fromUndefinedOr(bytes), (svg) => [0, 0, 10, 0, 0, 1, 1, 1, 0, 14, 0, svg.byteLength, svg]) });
    const face = openFace({ tables });
    assert.deepStrictEqual([face.hasColorSvg(), [0, 1, 2].map((glyph) => face.glyphSvg(glyph))], [bytes !== undefined, [undefined, bytes, undefined]]);
});
