import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { assert, describe, it, vi } from '@effect/vitest';
import { Array, Effect, Order, Schema, Struct } from 'effect';
import { Blob, Buffer, Face, Font, shape } from 'harfbuzzjs';
import { BaselineTag, MathConstant, StyleTag, SubsetFlag, SubsetSets, tagFromString, tagToString } from 'harfbuzzjs/constants';
import source subsetModule from 'harfbuzzjs/dist/harfbuzz-subset.wasm';
import { SubsetFace, SubsetInput, SubsetPlan, SubsetSet, Subsetter } from 'harfbuzzjs/subset';
import { Font as OpenTypeFont, Glyph, Path } from 'opentype.js';
import { woff2Decode } from 'woff-lib/decode';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const ENCODER = new TextEncoder();
const DECODER = new TextDecoder();
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const u16 = (value: number) => Uint8Array.of((value >>> 8) & 0xff, value & 0xff);
const u32 = (value: number) => Uint8Array.of((value >>> 24) & 0xff, (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff);

const concatBytes = (parts: readonly Uint8Array[]): Uint8Array => {
    const out = new Uint8Array(parts.reduce((sum, part) => sum + part.byteLength, 0));
    parts.reduce((offset, part) => {
        out.set(part, offset);
        return offset + part.byteLength;
    }, 0);
    return out;
};

const withTables = (sfnt: Uint8Array, additions: ReadonlyMap<string, Uint8Array>): Uint8Array => {
    const view = new DataView(sfnt.buffer, sfnt.byteOffset, sfnt.byteLength);
    const sfntVersion = view.getUint32(0);
    const existing = new Map(
        Array.makeBy(view.getUint16(4), (index) => {
            const at = 12 + index * 16;
            const offset = view.getUint32(at + 8);
            const length = view.getUint32(at + 12);
            return [tagToString(view.getUint32(at)), sfnt.slice(offset, offset + length)] as const;
        }),
    );
    const merged = Array.sortWith([...new Map([...existing, ...additions]).entries()], ([tag]) => tagFromString(tag) >>> 0, Order.Number);
    const numTables = merged.length;
    const entrySelector = Math.floor(Math.log2(numTables));
    const searchRange = 2 ** entrySelector * 16;
    const [, records] = Array.mapAccum(merged, 12 + numTables * 16, (offset, [tag, data]) => {
        const remainder = data.byteLength & 3;
        const padded = remainder === 0 ? data : concatBytes([data, new Uint8Array(4 - remainder)]);
        const paddedView = new DataView(padded.buffer, padded.byteOffset, padded.byteLength);
        const checksum = Array.makeBy(padded.byteLength / 4, (index) => paddedView.getUint32(index * 4)).reduce((sum, word) => (sum + word) >>> 0, 0);
        return [offset + padded.byteLength, { tag, data, padded, offset, checksum }] as const;
    });
    return concatBytes([u32(sfntVersion), u16(numTables), u16(searchRange), u16(entrySelector), u16(numTables * 16 - searchRange), ...records.flatMap(({ tag, checksum, offset, data }) => [u32(tagFromString(tag)), u32(checksum), u32(offset), u32(data.byteLength)]), ...records.map(Struct.get('padded'))]);
};

const boxPath = (width: number, height: number): Path => {
    const path = new Path();
    path.moveTo(0, 0);
    path.lineTo(width, 0);
    path.lineTo(width, height);
    path.lineTo(0, height);
    path.close();
    return path;
};

const makeSyntheticSfnt = (color = false): Uint8Array => {
    const font = new OpenTypeFont({
        familyName: 'HarfBuzzProbe',
        styleName: 'Regular',
        unitsPerEm: 1000,
        ascender: 800,
        descender: -200,
        createdTimestamp: 1_700_000_000,
        glyphs: [new Glyph({ name: '.notdef', unicode: 0, advanceWidth: 500, path: boxPath(400, 600) }), new Glyph({ name: 'A', unicode: 0x41, advanceWidth: 600, path: boxPath(500, 700) }), new Glyph({ name: 'V', unicode: 0x56, advanceWidth: 600, path: boxPath(500, 700) })],
    });
    const base = new Uint8Array(font.toArrayBuffer());
    return color
        ? withTables(
              base,
              new Map([
                  ['CPAL', concatBytes([u16(0), u16(2), u16(1), u16(2), u32(14), u16(0), Uint8Array.of(0x33, 0x22, 0xcc, 0xff, 0x88, 0x44, 0x11, 0xff)])],
                  ['COLR', concatBytes([u16(0), u16(1), u32(14), u32(20), u16(2), u16(1), u16(0), u16(2), u16(1), u16(0), u16(2), u16(1)])],
              ]),
          )
        : base;
};

const openFace = (sfnt: Uint8Array) => {
    const blob = new Blob(sfnt);
    const face = new Face(blob, 0);
    return { blob, face, font: new Font(face) };
};

const acquireSubset = <A extends { readonly destroy: () => void }>(create: () => A | undefined) => Effect.acquireRelease(Effect.sync(create).pipe(Effect.flatMap(Effect.fromNullishOr)), (held) => Effect.sync(held.destroy));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/harfbuzz constants and tag encoding', () => {
    it('exports OpenType and HarfBuzz constants matching specification values', () => {
        assert.strictEqual(StyleTag.WEIGHT, 0x77_67_68_74);
        assert.strictEqual(StyleTag.WIDTH, 0x77_64_74_68);
        assert.strictEqual(BaselineTag.ROMAN, 0x72_6f_6d_6e);
        assert.strictEqual(MathConstant.AXIS_HEIGHT, 5);
        assert.strictEqual(SubsetFlag.RETAIN_GIDS, 0x2);
        assert.strictEqual(SubsetFlag.PASSTHROUGH_UNRECOGNIZED, 0x20);
        assert.strictEqual(SubsetSets.UNICODE, 1);
        assert.strictEqual(SubsetSets.DROP_TABLE_TAG, 3);
    });

    it.each([
        { input: 'CFF', expectedTag: 0x43_46_46_20, expectedString: 'CFF ' },
        { input: 'A', expectedTag: 0x41_20_20_20, expectedString: 'A   ' },
        { input: '', expectedTag: 0x20_20_20_20, expectedString: '    ' },
        { input: 'GSUB', expectedTag: 0x47_53_55_42, expectedString: 'GSUB' },
        { input: 'OS/2', expectedTag: 0x4f_53_2f_32, expectedString: 'OS/2' },
    ])('space-pads short tag $input to 4 bytes', ({ input, expectedTag, expectedString }) => {
        const tag = tagFromString(input);
        assert.strictEqual(tag >>> 0, expectedTag);
        assert.strictEqual(tagToString(tag), expectedString);
    });

    it.prop(
        'round-trips every 1 to 4 character printable ASCII tag with trailing space padding',
        { raw: Schema.String.check(Schema.isPattern(/^[\u{20}-\u{7E}]{1,4}$/u)) },
        ({ raw }) => {
            const padded = raw.padEnd(4, ' ');
            const tag = tagFromString(raw);
            assert.strictEqual(tagToString(tag), padded);
            assert.strictEqual(tag >>> 0, ((padded.charCodeAt(0) << 24) | (padded.charCodeAt(1) << 16) | (padded.charCodeAt(2) << 8) | padded.charCodeAt(3)) >>> 0);
        },
        { arbitrary: { seed: 4001 } },
    );
});

describe('@rasm/harfbuzz restored tables, custom C++ bindings, and memory safety', () => {
    it('shapes legacy TrueType kern tables when GPOS is absent', () => {
        const kern = concatBytes([u16(0), u16(1), u16(0), u16(20), u16(1), u16(1), u16(6), u16(0), u16(0), u16(1), u16(2), u16(-120 & 0xff_ff)]);
        const opened = openFace(withTables(makeSyntheticSfnt(), new Map([['kern', kern]])));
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
        const feat = concatBytes([u32(0x00_01_00_00), u16(3), u16(0), u32(0), u16(1), u16(1), u32(48), u16(0), u16(260), u16(3), u16(1), u32(52), u16(0x80_00), u16(261), u16(17), u16(1), u32(56), u16(0), u16(262), u16(2), u16(270), u16(3), u16(271), u16(1), u16(272)]);
        const opened = openFace(withTables(makeSyntheticSfnt(), new Map([['feat', feat]])));
        assert.deepStrictEqual(
            opened.face.aatFeatures().map(({ type, defaultIndex, selectors }) => ({
                type,
                defaultIndex,
                selectors: selectors.map(({ enable, featureTags }) => ({ enable, featureTags })),
            })),
            [
                { type: 1, defaultIndex: undefined, selectors: [{ enable: 2, featureTags: ['liga'] }] },
                { type: 3, defaultIndex: 0, selectors: [{ enable: 3, featureTags: ['smcp'] }] },
                { type: 17, defaultIndex: undefined, selectors: [{ enable: 1, featureTags: ['aalt'] }] },
            ],
        );
    });

    it('resolves Windows LCID, Macintosh, and Unicode ltag name record languages', () => {
        const tags = ['fa-IR', 'ja-JP'].map((tag) => ENCODER.encode(tag));
        const [, ltagEntries] = Array.mapAccum(tags, 12 + tags.length * 4, (offset, bytes) => [offset + bytes.byteLength, { offset, length: bytes.byteLength }] as const);
        const ltag = concatBytes([u32(1), u32(0), u32(tags.length), ...ltagEntries.flatMap(({ offset, length }) => [u16(offset), u16(length)]), ...tags]);
        const opened = openFace(withTables(makeSyntheticSfnt(), new Map([['ltag', ltag]])));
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
        const metaEntries = (
            [
                ['dlng', 'Latn'],
                ['slng', 'Latn, Arab'],
            ] as const
        ).map(([tag, text]) => [tag, ENCODER.encode(text)] as const);
        const metaHeaderSize = 16 + metaEntries.length * 12;
        const [, metaRows] = Array.mapAccum(metaEntries, metaHeaderSize, (offset, [tag, bytes]) => [offset + bytes.byteLength, { tag, bytes, offset }] as const);
        const meta = concatBytes([u32(1), u32(0), u32(metaHeaderSize), u32(metaRows.length), ...metaRows.flatMap(({ tag, offset, bytes }) => [u32(tagFromString(tag)), u32(offset), u32(bytes.byteLength)]), ...metaRows.map(Struct.get('bytes'))]);
        const mathConstants = new Uint8Array(214);
        const mathView = new DataView(mathConstants.buffer);
        mathView.setInt16(0, 70);
        mathView.setInt16(12, 250);
        const math = concatBytes([u16(1), u16(0), u16(10), u16(0), u16(0), mathConstants]);
        const svgDoc = '<svg xmlns="http://www.w3.org/2000/svg" id="glyph1"/>';
        const svgBytes = ENCODER.encode(svgDoc);
        const svg = concatBytes([u16(0), u32(10), u32(0), u16(1), u16(1), u16(1), u32(14), u32(svgBytes.byteLength), svgBytes]);

        const opened = openFace(
            withTables(
                makeSyntheticSfnt(),
                new Map([
                    ['meta', meta],
                    ['MATH', math],
                    ['SVG ', svg],
                ]),
            ),
        );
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
});

describe('@rasm/harfbuzz Subsetter bijections, color preservation, and WASM memory safety', () => {
    it.effect(
        'produces exact old/new/unicode SubsetPlan bijections',
        Effect.fnUntraced(function* () {
            const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
            const interSfnt = yield* Effect.promise(() => woff2Decode(INTER_WOFF2));
            const original = openFace(interSfnt);
            const face = yield* acquireSubset(() => subsetter.createFace(interSfnt));
            const input = yield* acquireSubset(() => subsetter.createInput());
            const wanted = [0x41, 0x42, 0x43];
            wanted.forEach((cp) => {
                input.set(SubsetSets.UNICODE).add(cp);
            });
            const plan = yield* acquireSubset(() => subsetter.createPlan(face, input));
            const oldToNew = plan.oldToNewGlyphMapping();
            const newToOld = plan.newToOldGlyphMapping();
            const unicodeToOld = plan.unicodeToOldGlyphMapping();
            assert.strictEqual(oldToNew.size, newToOld.size);
            oldToNew.forEach((newGid, oldGid) => {
                assert.strictEqual(newToOld.get(newGid), oldGid);
            });
            wanted.forEach((cp) => {
                assert.strictEqual(unicodeToOld.get(cp), original.font.nominalGlyph(cp));
            });
            const subsetBytes = plan.execute();
            assert.isDefined(subsetBytes);
            const sub = openFace(subsetBytes);
            assert.deepStrictEqual([...sub.face.collectUnicodes()], wanted);
            wanted.forEach((cp) => {
                const originalGlyph = original.font.nominalGlyph(cp);
                const subsetGlyph = sub.font.nominalGlyph(cp);
                assert.isDefined(originalGlyph);
                assert.isDefined(subsetGlyph);
                assert.strictEqual(oldToNew.get(originalGlyph), subsetGlyph);
                assert.strictEqual(newToOld.get(subsetGlyph), originalGlyph);
            });
        }),
    );

    it.effect(
        'retains COLR and CPAL tables when subsetting a colored glyph',
        Effect.fnUntraced(function* () {
            const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
            const colorFace = yield* acquireSubset(() => subsetter.createFace(makeSyntheticSfnt(true)));
            const colorInput = yield* acquireSubset(() => subsetter.createInput());
            colorInput.set(SubsetSets.UNICODE).add(0x41);
            const colorSubset = subsetter.subset(colorFace, colorInput);
            assert.isDefined(colorSubset);
            const openedColor = openFace(colorSubset);
            assert.isTrue(openedColor.face.hasColorLayers());
            assert.includeMembers(openedColor.face.tableTags(), ['COLR', 'CPAL']);
        }),
    );

    it.effect(
        'makes SubsetFace, SubsetInput, and SubsetPlan destroy idempotent without double-freeing WASM pointers',
        Effect.fnUntraced(function* () {
            const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
            const countedWasm = {
                ...subsetter.wasm,
                hb_face_destroy: vi.fn<typeof subsetter.wasm.hb_face_destroy>(subsetter.wasm.hb_face_destroy),
                free: vi.fn<typeof subsetter.wasm.free>(subsetter.wasm.free),
                hb_subset_input_destroy: vi.fn<typeof subsetter.wasm.hb_subset_input_destroy>(subsetter.wasm.hb_subset_input_destroy),
                hb_subset_plan_destroy: vi.fn<typeof subsetter.wasm.hb_subset_plan_destroy>(subsetter.wasm.hb_subset_plan_destroy),
            };
            const face = yield* acquireSubset(() => new SubsetFace(countedWasm, makeSyntheticSfnt(), 0));
            const input = yield* acquireSubset(() => new SubsetInput(countedWasm, countedWasm.hb_subset_input_create_or_fail()));
            input.set(SubsetSets.UNICODE).add(0x41);
            const plan = yield* acquireSubset(() => new SubsetPlan(countedWasm, countedWasm.hb_subset_plan_create_or_fail(face.ptr, input.ptr)));

            plan.destroy();
            plan.destroy();
            input.destroy();
            input.destroy();
            face.destroy();
            face.destroy();

            assert.deepStrictEqual(countedWasm.hb_face_destroy.mock.calls, [[face.ptr]]);
            assert.deepStrictEqual(countedWasm.hb_subset_input_destroy.mock.calls, [[input.ptr]]);
            assert.deepStrictEqual(countedWasm.hb_subset_plan_destroy.mock.calls, [[plan.ptr]]);
            assert.lengthOf(countedWasm.free.mock.calls, 1);
        }),
    );

    it.effect(
        'does not allocate while reading inverted SubsetSets, with or without exceptions',
        Effect.fnUntraced(function* () {
            const subsetter = yield* Effect.promise(() => Subsetter.instantiate(subsetModule));
            const input = yield* acquireSubset(() => subsetter.createInput());
            const unicodes = input.set(SubsetSets.UNICODE);
            assert.deepStrictEqual(unicodes.values(), new Uint32Array([]));
            unicodes.add(0x42);
            unicodes.add(0x41);
            assert.deepStrictEqual(unicodes.values(), new Uint32Array([0x41, 0x42]));
            const allocate = vi.fn<typeof unicodes.wasm.malloc>(() => 0);
            const read = new SubsetSet({ ...unicodes.wasm, malloc: allocate }, unicodes.ptr);
            unicodes.invert();
            assert.isUndefined(read.values());
            assert.deepStrictEqual(allocate.mock.calls, []);
            unicodes.invert();
            assert.deepStrictEqual(unicodes.values(), new Uint32Array([0x41, 0x42]));
            unicodes.clear();
            unicodes.invert();
            assert.isUndefined(read.values());
            assert.deepStrictEqual(allocate.mock.calls, []);
        }),
    );
});
