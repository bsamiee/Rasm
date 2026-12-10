import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { gzipSync } from 'node:zlib';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { SearchError } from '@rasm/search/errors';
import { TypographyError } from '@rasm/typography/errors';
import { CharacterSets } from '@rasm/typography/font/character-sets';
import { Face } from '@rasm/typography/font/face';
import { FontFallback } from '@rasm/typography/font/fallback';
import { Names } from '@rasm/typography/font/names';
import { Paint } from '@rasm/typography/font/paint';
import { FontStack } from '@rasm/typography/font/stack';
import { Tables } from '@rasm/typography/font/tables';
import { Variations } from '@rasm/typography/font/variations';
import { TypeScale } from '@rasm/typography/scale';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Array, Effect, Equal, ErrorReporter, Layer, Option, Order, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Blob, Face as HarfBuzzFace } from 'harfbuzzjs';
import { tagFromString, tagToString } from 'harfbuzzjs/constants';
import { Font as OpenTypeFont, Glyph, Path } from 'opentype.js';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const ENCODER = new TextEncoder();
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const SOURCE_SERIF_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2'));
const GOOGLE_SANS_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2'));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const u16 = (value: number) => Uint8Array.of((value >>> 8) & 0xff, value & 0xff);
const i16 = (value: number) => u16(value & 0xff_ff);
const u32 = (value: number) => Uint8Array.of((value >>> 24) & 0xff, (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff);
const fixed = (value: number) => u32(Math.round(value * 0x1_00_00) >>> 0);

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
        const rem = data.byteLength & 3;
        const padded = rem === 0 ? data : concatBytes([data, new Uint8Array(4 - rem)]);
        const paddedView = new DataView(padded.buffer, padded.byteOffset, padded.byteLength);
        const checksum = Array.makeBy(padded.byteLength / 4, (index) => paddedView.getUint32(index * 4)).reduce((sum, word) => (sum + word) >>> 0, 0);
        return [offset + padded.byteLength, { tag, data, padded, offset, checksum }] as const;
    });
    return concatBytes([
        u32(view.getUint32(0)),
        u16(numTables),
        u16(searchRange),
        u16(entrySelector),
        u16(numTables * 16 - searchRange),
        ...records.flatMap(({ tag, checksum, offset, data }) => [u32(tagFromString(tag)), u32(checksum), u32(offset), u32(data.byteLength)]),
        ...records.map(Struct.get('padded')),
    ]);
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

const makeBaseFont = (options: { readonly family?: string; readonly style?: string; readonly color?: boolean } = {}): Uint8Array => {
    const font = new OpenTypeFont({
        familyName: options.family ?? 'TablesProbe',
        styleName: options.style ?? 'Regular',
        unitsPerEm: 1000,
        ascender: 800,
        descender: -200,
        createdTimestamp: 1_700_000_000,
        glyphs: [
            new Glyph({ name: '.notdef', unicode: 0, advanceWidth: 500, path: boxPath(400, 600) }),
            new Glyph({ name: 'A', unicode: 0x41, advanceWidth: 600, path: boxPath(500, 700) }),
            new Glyph({ name: 'B', unicode: 0x42, advanceWidth: 600, path: boxPath(500, 700) }),
            new Glyph({ name: 'eacute', unicode: 0xe9, advanceWidth: 550, path: boxPath(450, 500) }),
        ],
    });
    if (options.color === true) {
        font.palettes.extend(['#ff0000ff', '#0000ffff']);
        font.palettes.extend(['#00ff00ff', '#ffff00ff']);
        font.layers.add(1, [
            { glyph: 1, paletteIndex: 0 },
            { glyph: 2, paletteIndex: 1 },
        ]);
    }
    return new Uint8Array(font.toArrayBuffer());
};

const makeOpbdWithLookup = (lookupHeader: Uint8Array, boundsOffset: number, bounds: { readonly left: number; readonly top: number; readonly right: number; readonly bottom: number }): Uint8Array => {
    const header = concatBytes([fixed(1), u16(0), lookupHeader]);
    const padding = new Uint8Array(Math.max(0, boundsOffset - header.byteLength));
    return concatBytes([header, padding, i16(bounds.left), i16(bounds.top), i16(bounds.right), i16(bounds.bottom)]);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography binary Tables, Names, and TypographyError', () => {
    it.effect.each([
        { label: 'installable', fsType: 0x00_00, expected: { permission: 'installable', subsetting: true, outlines: true } },
        { label: 'editable + no subsetting', fsType: 0x01_08, expected: { permission: 'editable', subsetting: false, outlines: true } },
        { label: 'preview + bitmap only', fsType: 0x02_04, expected: { permission: 'preview', subsetting: true, outlines: false } },
        { label: 'restricted', fsType: 0x00_02, expected: { permission: 'restricted', subsetting: true, outlines: true } },
    ] as const)(
        'decodes OS/2 fsType flags for $label',
        Effect.fnUntraced(function* ({ fsType, expected }) {
            const base = makeBaseFont();
            const os2 = new Uint8Array(78);
            const view = new DataView(os2.buffer);
            view.setUint16(8, fsType);
            view.setInt16(68, 760);
            view.setInt16(70, -240);
            const handle = new HarfBuzzFace(new Blob(withTables(base, new Map([['OS/2', os2]]))), 0);
            const tables = yield* Tables.of(handle, 'probe');
            assert.deepStrictEqual(Option.getOrUndefined(tables.fsType), expected);
            assert.deepStrictEqual(Option.getOrUndefined(tables.typo), { ascender: 760, descender: -240 });
        }),
    );

    it.effect.each([
        { label: 'format 0 simple array', lookup: concatBytes([u16(0), u16(0), u16(20), u16(0), u16(0)]), boundsOffset: 20 },
        { label: 'format 2 segment single', lookup: concatBytes([u16(2), u16(6), u16(1), u16(6), u16(0), u16(0), u16(1), u16(1), u16(32)]), boundsOffset: 32 },
        { label: 'format 4 segment array', lookup: concatBytes([u16(4), u16(6), u16(1), u16(6), u16(0), u16(0), u16(1), u16(1), u16(18), u16(36)]), boundsOffset: 36 },
        { label: 'format 6 single table', lookup: concatBytes([u16(6), u16(4), u16(1), u16(4), u16(0), u16(0), u16(1), u16(32)]), boundsOffset: 32 },
        { label: 'format 8 trimmed array', lookup: concatBytes([u16(8), u16(1), u16(1), u16(24)]), boundsOffset: 24 },
        { label: 'format 10 extended array', lookup: concatBytes([u16(10), u16(2), u16(1), u16(1), u16(24)]), boundsOffset: 24 },
    ] as const)(
        'parses AAT opbd lookup $label',
        Effect.fnUntraced(function* ({ lookup, boundsOffset }) {
            const opbd = makeOpbdWithLookup(lookup, boundsOffset, { left: 25, top: 0, right: 30, bottom: 0 });
            const handle = new HarfBuzzFace(new Blob(withTables(makeBaseFont(), new Map([['opbd', opbd]]))), 0);
            const tables = yield* Tables.of(handle, 'probe');
            assert.strictEqual(tables.opticalBounds.left.get(1), 25);
            assert.strictEqual(tables.opticalBounds.right.get(1), -30);
        }),
    );

    it.effect(
        'parses AAT lcar ligature carets and STAT formats 1, 2, 3, 4 with elidedFallbackNameID',
        Effect.fnUntraced(function* () {
            const lcar = concatBytes([fixed(1), u16(0), u16(8), u16(1), u16(1), u16(16), new Uint8Array(2), u16(2), i16(250), i16(500)]);
            const designAxesOffset = 20;
            const axisValueArrayOffset = 36;
            const axisValueOffsets = concatBytes([u16(8), u16(20), u16(40), u16(56)]);
            const format1 = concatBytes([u16(1), u16(0), u16(0x00_02), u16(260), fixed(400)]);
            const format2 = concatBytes([u16(2), u16(0), u16(0), u16(261), fixed(700), fixed(650), fixed(750)]);
            const format3 = concatBytes([u16(3), u16(1), u16(0x00_01), u16(262), fixed(0), fixed(1)]);
            const format4 = concatBytes([u16(4), u16(2), u16(0), u16(263), u16(0), fixed(700), u16(1), fixed(1)]);
            const stat = concatBytes([
                u16(1),
                u16(1),
                u16(8),
                u16(2),
                u32(designAxesOffset),
                u16(4),
                u32(axisValueArrayOffset),
                u16(299),
                u32(tagFromString('wght')),
                u16(256),
                u16(0),
                u32(tagFromString('ital')),
                u16(257),
                u16(1),
                axisValueOffsets,
                format1,
                format2,
                format3,
                format4,
            ]);
            const handle = new HarfBuzzFace(
                new Blob(
                    withTables(
                        makeBaseFont(),
                        new Map([
                            ['lcar', lcar],
                            ['STAT', stat],
                        ]),
                    ),
                ),
                0,
            );
            const tables = yield* Tables.of(handle, 'probe');
            assert.deepStrictEqual(tables.carets.get(1), [250, 500]);
            assert.strictEqual(Option.getOrUndefined(tables.stat.fallbackNameId), 299);
            assert.strictEqual(tables.stat.values.length, 4);
            assert.strictEqual(tables.stat.values[0]?.elidable, true);
            assert.deepStrictEqual(tables.stat.values[1]?.values['wght'], { _tag: 'Range', min: 650, nominal: 700, max: 750 });
            assert.strictEqual(tables.stat.values[2]?.olderSibling, true);
            assert.deepStrictEqual(tables.stat.values[2]?.values['ital'], { _tag: 'Point', value: 0, linked: Option.some(1) });
            assert.deepStrictEqual(Object.keys(tables.stat.values[3]?.values ?? {}), ['wght', 'ital']);
        }),
    );

    it.effect(
        'spells 16.16 coordinates in shortest Adobe TN#5902 form, truncates >127-char names via SHA-1, and decodes Mac encodings',
        Effect.fnUntraced(function* () {
            assert.strictEqual(Names.spelled(0), '0');
            assert.strictEqual(Names.spelled(0.5), '.5');
            assert.strictEqual(Names.spelled(-0.5), '-.5');
            assert.strictEqual(Names.spelled(400), '400');
            assert.strictEqual(Names.spelled(12.25), '12.25');

            const decoded = Schema.decodeSync(Names.Generated)('Inter_700wght_-10slnt');
            assert.deepStrictEqual(decoded, { prefix: 'Inter', variations: { wght: 700, slnt: -10 } });

            const handle = new HarfBuzzFace(new Blob(makeBaseFont()), 0);
            const names = Names.of(handle, [
                Tables.NameRecord.make({ platformId: 1, encodingId: 0, languageId: 0, nameId: 1, data: ENCODER.encode('A'.repeat(120)) }),
                Tables.NameRecord.make({ platformId: 1, encodingId: 1, languageId: 11, nameId: 4, data: Uint8Array.of(0x82, 0xa0) }),
            ]);
            assert.strictEqual(Option.getOrUndefined(names.find('fullName', 'ja')), 'あ');
            const longName = yield* names.generated('UltraExpandedExtraBoldCondensedItalic').pipe(Effect.provide(Digest.layerWebCrypto));
            assert.isTrue(Option.isSome(longName));
            const spelled = Option.getOrThrow(longName);
            assert.strictEqual(spelled.length, 127);
            assert.isTrue(spelled.endsWith('...'));

            const unreadable = TypographyError.of({ _tag: 'Unreadable' }, 'bad.ttf');
            const unmapped = TypographyError.of({ _tag: 'Unmapped', characters: ['x'] }, 'probe');
            assert.strictEqual(unreadable[ErrorReporter.severity], 'Warn');
            assert.isFalse(unreadable[ErrorReporter.ignore]);
            assert.strictEqual(unmapped[ErrorReporter.severity], 'Info');
            assert.isTrue(unmapped[ErrorReporter.ignore]);
        }),
    );

    it.prop(
        'round-trips Names.spelled to the exact nearest 16.16 fixed-point value',
        { fixedUnits: Schema.Int.check(Schema.isBetween({ minimum: -65_536 * 500, maximum: 65_536 * 500 })) },
        ({ fixedUnits }) => {
            const spelled = Names.spelled(fixedUnits / 65_536);
            assert.strictEqual(Math.round(Number(spelled) * 65_536), fixedUnits);
        },
        { arbitrary: { seed: 4202 } },
    );
});

describe('@rasm/typography Face, Variations, Palettes, Paint, FontStack, Fallback, CharacterSets, and TypeScale', () => {
    it.layer(FACE_LAYER, { excludeTestServices: true })('Face and font services', (methods) => {
        methods.effect(
            'opens variable WOFF2 faces with cache identity, rejects corrupt bytes and unknown selections, and checks NFC/presentation coverage',
            Effect.fnUntraced(function* () {
                const interA = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const interB = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                assert.strictEqual(interA, interB);
                assert.isTrue(Equal.equals(interA, interB));
                assert.isAbove(interA.axes.length, 0);
                assert.isTrue(interA.covers('A'));
                assert.isTrue(interA.covers('e\u{0301}'));
                assert.isFalse(interA.covers('A', 'emoji'));
                assert.isAbove(interA.aspect('cap-height'), 0.5);
                assert.isAbove(interA.aspect('ex-height'), 0.3);

                const bad = yield* Effect.flip(Face.open(Face.Source.make({ data: Uint8Array.of(1, 2, 3, 4) })));
                assert.isTrue(Schema.is(TypographyError)(bad));
                assert.strictEqual(bad.reason._tag, 'Unreadable');

                const missing = yield* Effect.flip(Face.open(Face.Source.make({ data: INTER_WOFF2, postscriptName: Option.some('NoSuchInstance-Bold') })));
                assert.isTrue(Schema.is(SearchError)(missing));

                const flex = yield* Face.open(Face.Source.make({ data: GOOGLE_SANS_WOFF2 }));
                const resolved = Variations.resolve(flex, CharacterStyle.make({ weight: 9999, width: 10, slope: { _tag: 'Oblique', angle: 12 }, size: 24 }));
                const wghtAxis = flex.axes.find((axis) => axis.tag === 'wght');
                assert.isDefined(wghtAxis);
                assert.strictEqual(resolved['wght'], wghtAxis.max);
                assert.isTrue(Option.isSome(Variations.name(flex, { wght: 400 })));
            }),
        );

        methods.effect(
            'selects and mixes CPAL palettes and paints COLRv0 and gzipped SVG glyphs',
            Effect.fnUntraced(function* () {
                const colorFace = yield* Face.open(Face.Source.make({ data: makeBaseFont({ color: true }) }));
                assert.strictEqual(colorFace.palettes.palettes.length, 2);
                const firstPalette = colorFace.palettes.select({ base: 0 });
                const mixedPalette = colorFace.palettes.select({
                    mix: [
                        { palette: { base: 0 }, weight: 0.5 },
                        { palette: { base: 1 }, weight: 0.5 },
                    ],
                });
                assert.strictEqual(firstPalette.length, 2);
                assert.strictEqual(mixedPalette.length, 2);
                assert.isFalse(mixedPalette[0]?.equals(firstPalette[0] ?? Color.of(Color.gamuts.sRGB.space, [0, 0, 0])));

                const painted = yield* Paint.of(colorFace, 1, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
                assert.isTrue(Option.isSome(painted));
                assert.strictEqual(Option.getOrThrow(painted)._tag, 'Group');

                const svgText = '<svg xmlns="http://www.w3.org/2000/svg"><rect width="100" height="100"/></svg>';
                const gzSvg = gzipSync(ENCODER.encode(svgText));
                const svgTable = concatBytes([u16(0), u32(10), u32(0), u16(1), u16(1), u16(1), u32(14), u32(gzSvg.byteLength), gzSvg]);
                const svgFace = yield* Face.open(Face.Source.make({ data: withTables(makeBaseFont(), new Map([['SVG ', svgTable]])) }));
                const svgPaint = yield* Paint.of(svgFace, 1, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
                assert.isTrue(Option.isSome(svgPaint));
                assert.strictEqual(Option.getOrThrow(svgPaint)._tag, 'Transform');
                const nonePaint = yield* Paint.of(svgFace, 2, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
                assert.isTrue(Option.isNone(nonePaint));
            }),
        );

        methods.effect(
            'matches CSS Fonts 4 FontStack families, solves FontFallback overrides, and evaluates CharacterSets and TypeScale',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
                const probe = yield* Face.open(Face.Source.make({ data: makeBaseFont() }));

                const stack = FontStack.of([probe], [inter]);
                const boldMatch = stack.match(CharacterStyle.make({ weight: 700, slope: { _tag: 'Oblique', angle: 14 } }));
                assert.isTrue(boldMatch[0].synthesis.bold);
                assert.strictEqual(Option.getOrUndefined(boldMatch[0].synthesis.slant), 14);
                assert.isFalse(boldMatch[1].synthesis.bold);

                const runs = stack.runs('Axyz', CharacterStyle.make({}));
                assert.strictEqual(runs.length, 2);
                assert.strictEqual(runs[0]?.face, probe);
                assert.strictEqual(runs[1]?.face, inter);
                assert.deepStrictEqual(stack.missing('A\u{10_FF_FD}', CharacterStyle.make({})), ['\u{10_FF_FD}']);

                const fallback = yield* FontFallback.of(inter, serif, { language: 'en', text: 'Hello World', size: 16 });
                assert.isAbove(fallback.sizeAdjust, 0.5);
                assert.isBelow(fallback.sizeAdjust, 2);
                assert.isTrue(fallback.descriptors()['size-adjust'].endsWith('%'));

                const unmapped = yield* Effect.flip(FontFallback.of(inter, probe, { language: 'en', text: 'xyz', size: 16 }));
                assert.strictEqual(unmapped.reason._tag, 'Unmapped');

                const decodedSets = yield* CharacterSets.decode('Latin\tMissing\nU+0041\tU+10FFFD\n0x42\t\n');
                const { covered, missing } = decodedSets.coverage(probe);
                assert.deepStrictEqual([...(covered.sets['Latin'] ?? [])], ['A', 'B']);
                assert.deepStrictEqual([...(missing.sets['Missing'] ?? [])], ['\u{10_FF_FD}']);

                const exemplars = yield* CharacterSets.exemplars('en');
                assert.isTrue(exemplars.sets['main']?.has('a') ?? false);

                const scale = TypeScale.make({
                    width: { min: 320, max: 1280 },
                    size: { min: 16, max: 20 },
                    ratio: { min: 1.2, max: 1.25 },
                    range: { negative: 1, positive: 2 },
                    leading: [
                        { size: 14, ratio: 1.6 },
                        { size: 32, ratio: 1.2 },
                    ],
                    tracking: [
                        { size: 14, em: 0.01 },
                        { size: 32, em: -0.02 },
                    ],
                });
                const steps = scale.steps();
                assert.deepStrictEqual(steps.map(Struct.get('step')), [-1, 0, 1, 2]);
                assert.isTrue(Array.window(steps, 2).every(([low, high]) => low.size.min < high.size.min && low.size.max < high.size.max));
            }),
        );
    });
});
