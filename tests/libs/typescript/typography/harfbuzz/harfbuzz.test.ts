import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Array, Effect } from 'effect';
import { Blob, Buffer, Face, Font, shape } from 'harfbuzzjs';
import { MathConstant } from 'harfbuzzjs/constants';
import { woff2Decode } from 'woff-lib/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder();
const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));

const PROBE = syntheticFont({
    family: 'HarfBuzzProbe',
    glyphs: [
        { name: 'A', unicode: 0x41, advance: 600, right: 500, top: 700 },
        { name: 'V', unicode: 0x56, advance: 600, right: 500, top: 700 },
    ],
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFace = (sfnt: Uint8Array) => {
    const blob = new Blob(sfnt);
    const face = new Face(blob, 0);
    return { blob, face, font: new Font(face) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('shapes legacy TrueType kern tables when GPOS is absent', () => {
    const opened = openFace(syntheticFont(PROBE, { tables: { kern: [0, 1, 0, 20, 1, 1, 6, 0, 0, 1, 2, -120] } }));
    const buffer = new Buffer();
    buffer.addText('AV');
    buffer.guessSegmentProperties();
    shape(opened.font, buffer);
    const [first, second] = buffer.getGlyphPositions();
    assert.isDefined(first);
    assert.isDefined(second);
    assert.strictEqual(first.xAdvance, 540);
    assert.strictEqual(second.xOffset, -60);
    assert.strictEqual(second.xAdvance, 540);
});

it('maps AAT feat selectors to OpenType feature tags including LETTER_CASE small caps and CHARACTER_ALTERNATIVES', () => {
    const opened = openFace(syntheticFont(PROBE, { tables: { feat: [1, 0, 3, 0, 0, 0, 1, 1, 0, 48, 0, 260, 3, 1, 0, 52, 0x80_00, 261, 17, 1, 0, 56, 0, 262, 2, 270, 3, 271, 1, 272] } }));
    assert.deepStrictEqual(
        opened.face.aatFeatures().map(({ type, defaultIndex, selectors }) => ({ type, defaultIndex, selectors: selectors.map(({ enable, featureTags }) => ({ enable, featureTags })) })),
        [
            { type: 1, defaultIndex: undefined, selectors: [{ enable: 2, featureTags: ['liga'] }] },
            { type: 3, defaultIndex: 0, selectors: [{ enable: 3, featureTags: ['smcp'] }] },
            { type: 17, defaultIndex: undefined, selectors: [{ enable: 1, featureTags: ['aalt'] }] },
        ],
    );
});

it('resolves Windows LCID, Macintosh, and Unicode ltag name record languages', () => {
    const opened = openFace(syntheticFont(PROBE, { tables: { ltag: [0, 1, 0, 0, 0, 2, 20, 5, 25, 5, 'fa-IR', 'ja-JP'] } }));
    assert.strictEqual(opened.face.getNameRecordLanguage(3, 0x04_09), 'en');
    assert.strictEqual(opened.face.getNameRecordLanguage(3, 0x04_0c), 'fr');
    assert.strictEqual(opened.face.getNameRecordLanguage(3, 0x04_01), 'ar');
    assert.strictEqual(opened.face.getNameRecordLanguage(3, 0x08_04), 'zh-cn');
    assert.strictEqual(opened.face.getNameRecordLanguage(1, 0), 'en');
    assert.strictEqual(opened.face.getNameRecordLanguage(1, 1), 'fr');
    assert.strictEqual(opened.face.getNameRecordLanguage(0, 0), 'fa-ir');
    assert.strictEqual(opened.face.getNameRecordLanguage(0, 1), 'ja-jp');
    assert.isUndefined(opened.face.getNameRecordLanguage(3, 0xff_ff));
});

it('exposes meta, MATH, and SVG tables restored from HB_TINY', () => {
    const svgDoc = '<svg xmlns="http://www.w3.org/2000/svg" id="glyph1"/>';

    const opened = openFace(syntheticFont(PROBE, { tables: { meta: [0, 1, 0, 0, 0, 40, 0, 2, 'dlng', 0, 40, 0, 4, 'slng', 0, 44, 0, 10, 'Latn', 'Latn, Arab'], MATH: [1, 0, 10, 0, 0, 70, ...Array.replicate(0, 5), 250, ...Array.replicate(0, 100)], 'SVG ': [0, 0, 10, 0, 0, 1, 1, 1, 0, 14, 0, svgDoc.length, svgDoc] } }));
    assert.deepStrictEqual(opened.face.metaTags().toSorted(), ['dlng', 'slng']);
    assert.strictEqual(DECODER.decode(opened.face.meta('dlng')), 'Latn');
    assert.strictEqual(DECODER.decode(opened.face.meta('slng')), 'Latn, Arab');
    assert.isUndefined(opened.face.meta('xxxx'));
    assert.isTrue(opened.face.hasMath());
    assert.strictEqual(opened.font.mathConstant(MathConstant.SCRIPT_PERCENT_SCALE_DOWN), 70);
    assert.strictEqual(opened.font.mathConstant(MathConstant.AXIS_HEIGHT), 250);
    assert.isTrue(opened.face.hasColorSvg());
    assert.strictEqual(DECODER.decode(opened.face.glyphSvg(1)), svgDoc);
    assert.isUndefined(opened.face.glyphSvg(0));
});

it.effect(
    'copies collectUnicodes and referenceTable out of WASM linear memory so caller mutation cannot corrupt subsequent reads',
    Effect.fnUntraced(function* () {
        const interSfnt = yield* Effect.promise(() => woff2Decode(INTER_WOFF2));
        const opened = openFace(interSfnt);
        const unicodes = opened.face.collectUnicodes();
        const head = opened.face.referenceTable('head');
        assert.isDefined(head);
        const [originalFirstCodePoint] = unicodes;
        const [originalHeadByte] = head;
        assert.isDefined(originalFirstCodePoint);
        assert.isDefined(originalHeadByte);
        unicodes[0] = 0xde_ad_be_ef;
        head[0] = originalHeadByte ^ 0xff;
        assert.strictEqual(opened.face.collectUnicodes()[0], originalFirstCodePoint);
        const rereadHead = opened.face.referenceTable('head');
        assert.isDefined(rereadHead);
        assert.strictEqual(rereadHead[0], originalHeadByte);
    }),
);
