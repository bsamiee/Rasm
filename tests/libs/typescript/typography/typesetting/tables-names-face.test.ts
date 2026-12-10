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
import { Paint } from '@rasm/typography/font/paint';
import { FontStack } from '@rasm/typography/font/stack';
import { Variations } from '@rasm/typography/font/variations';
import { TypeScale } from '@rasm/typography/scale';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, ErrorReporter, Layer, Option, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { tagFromString } from 'harfbuzzjs/constants';
import { woff2Decode } from 'woff-lib/decode';
import { SyntheticFont } from '#/synthetic-font';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REQUIRE = createRequire(import.meta.url);
const ENCODER = new TextEncoder();
const INTER_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
const GOOGLE_SANS_WOFF2 = readFileSync(REQUIRE.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2'));
const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);
const BASE_GLYPHS = [
    { name: 'A', unicode: 0x41, advance: 600, right: 500, top: 700 },
    { name: 'B', unicode: 0x42, advance: 600, right: 500, top: 700 },
    { name: 'eacute', unicode: 0xe9, advance: 550, right: 450, top: 500 },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/typography binary tables, names, Face, Variations, Paint, FontStack, Fallback, CharacterSets, and TypeScale', () => {
    it.layer(FACE_LAYER, { excludeTestServices: true })('Face table decoding and font services', (methods) => {
        methods.effect.each([
            { label: 'installable', fsType: 0x00_00, expected: { permission: 'installable', subsetting: true, outlines: true } },
            { label: 'editable + no subsetting', fsType: 0x01_08, expected: { permission: 'editable', subsetting: false, outlines: true } },
            { label: 'preview + bitmap only', fsType: 0x02_04, expected: { permission: 'preview', subsetting: true, outlines: false } },
            { label: 'restricted', fsType: 0x00_02, expected: { permission: 'restricted', subsetting: true, outlines: true } },
        ] as const)(
            'decodes OS/2 fsType flags and typo metrics for $label through Face.open',
            Effect.fnUntraced(function* ({ fsType, expected }) {
                const os2 = new Uint8Array(78);
                const view = new DataView(os2.buffer);
                view.setUint16(8, fsType);
                view.setInt16(68, 760);
                view.setInt16(70, -240);
                const face = yield* Face.open(Face.Source.make({ data: SyntheticFont.build({ glyphs: BASE_GLYPHS, tables: new Map([['OS/2', os2]]) }) }));
                assert.deepStrictEqual(Option.getOrUndefined(face.embedding), expected);
                assert.deepStrictEqual(Option.getOrUndefined(face.metrics.extents.typo), { ascender: 0.76, descender: -0.24 });
            }),
        );

        methods.effect.each([
            { label: 'format 0 simple array', lookup: SyntheticFont.concat([SyntheticFont.u16(0), SyntheticFont.u16(0), SyntheticFont.u16(20), SyntheticFont.u16(0), SyntheticFont.u16(0)]), boundsOffset: 20 },
            { label: 'format 2 segment single', lookup: SyntheticFont.concat([SyntheticFont.u16(2), SyntheticFont.u16(6), SyntheticFont.u16(1), SyntheticFont.u16(6), SyntheticFont.u16(0), SyntheticFont.u16(0), SyntheticFont.u16(1), SyntheticFont.u16(1), SyntheticFont.u16(32)]), boundsOffset: 32 },
            { label: 'format 4 segment array', lookup: SyntheticFont.concat([SyntheticFont.u16(4), SyntheticFont.u16(6), SyntheticFont.u16(1), SyntheticFont.u16(6), SyntheticFont.u16(0), SyntheticFont.u16(0), SyntheticFont.u16(1), SyntheticFont.u16(1), SyntheticFont.u16(18), SyntheticFont.u16(36)]), boundsOffset: 36 },
            { label: 'format 6 single table', lookup: SyntheticFont.concat([SyntheticFont.u16(6), SyntheticFont.u16(4), SyntheticFont.u16(1), SyntheticFont.u16(4), SyntheticFont.u16(0), SyntheticFont.u16(0), SyntheticFont.u16(1), SyntheticFont.u16(32)]), boundsOffset: 32 },
            { label: 'format 8 trimmed array', lookup: SyntheticFont.concat([SyntheticFont.u16(8), SyntheticFont.u16(1), SyntheticFont.u16(1), SyntheticFont.u16(24)]), boundsOffset: 24 },
            { label: 'format 10 extended array', lookup: SyntheticFont.concat([SyntheticFont.u16(10), SyntheticFont.u16(2), SyntheticFont.u16(1), SyntheticFont.u16(1), SyntheticFont.u16(24)]), boundsOffset: 24 },
        ] as const)(
            'parses AAT opbd lookup $label through face.layout.opticalBound',
            Effect.fnUntraced(function* ({ lookup, boundsOffset }) {
                const header = SyntheticFont.concat([SyntheticFont.fixed(1), SyntheticFont.u16(0), lookup]);
                const opbd = SyntheticFont.concat([header, new Uint8Array(Math.max(0, boundsOffset - header.byteLength)), SyntheticFont.i16(25), SyntheticFont.i16(0), SyntheticFont.i16(30), SyntheticFont.i16(0)]);
                const face = yield* Face.open(Face.Source.make({ data: SyntheticFont.build({ glyphs: BASE_GLYPHS, tables: new Map([['opbd', opbd]]) }) }));
                assert.strictEqual(Option.getOrUndefined(face.layout.opticalBound(face.font, 1, 'left')), 0.025);
                assert.strictEqual(Option.getOrUndefined(face.layout.opticalBound(face.font, 1, 'right')), -0.03);
            }),
        );

        methods.effect(
            'parses AAT lcar carets, STAT formats 1-4 with fallback, meta dlng/slng, Mac Shift_JIS names, and Adobe TN#5902 >127-char truncation',
            Effect.fnUntraced(function* () {
                const { u16, i16, u32, fixed, concat, utf16Be, nameTable } = SyntheticFont;
                const lcar = concat([fixed(1), u16(0), u16(8), u16(1), u16(1), u16(16), new Uint8Array(2), u16(2), i16(250), i16(500)]);
                const stat = concat([
                    u16(1),
                    u16(1),
                    u16(8),
                    u16(2),
                    u32(20),
                    u16(5),
                    u32(36),
                    u16(299),
                    u32(tagFromString('wght')),
                    u16(256),
                    u16(0),
                    u32(tagFromString('ital')),
                    u16(257),
                    u16(1),
                    concat([u16(10), u16(22), u16(42), u16(58), u16(78)]),
                    concat([u16(1), u16(0), u16(0x00_02), u16(260), fixed(400)]),
                    concat([u16(2), u16(0), u16(0), u16(261), fixed(700), fixed(650), fixed(750)]),
                    concat([u16(3), u16(1), u16(0x00_02), u16(262), fixed(0), fixed(1)]),
                    concat([u16(4), u16(2), u16(0), u16(263), u16(0), fixed(700), u16(1), fixed(1)]),
                    concat([u16(1), u16(0), u16(0x00_01), u16(264), fixed(300)]),
                ]);
                const dlng = ENCODER.encode('en, fa');
                const slng = ENCODER.encode('Latn, Arab');
                const meta = concat([u32(1), u32(0), u32(40), u32(2), u32(tagFromString('dlng')), u32(40), u32(dlng.byteLength), u32(tagFromString('slng')), u32(40 + dlng.byteLength), u32(slng.byteLength), dlng, slng]);
                const names = nameTable([
                    { platformId: 1, encodingId: 1, languageId: 11, nameId: 4, data: Uint8Array.of(0x82, 0xa0) },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 1, data: utf16Be('TablesProbe') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 2, data: utf16Be('Regular') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 6, data: utf16Be('TablesProbe-Regular') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 256, data: utf16Be('Weight') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 257, data: utf16Be('Italic') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 260, data: utf16Be('Regular') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 261, data: utf16Be('Bold') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 262, data: utf16Be('Roman') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 263, data: utf16Be('Bold Italic') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 264, data: utf16Be('Light') },
                    { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 299, data: utf16Be('Fallback') },
                ]);
                const face = yield* Face.open(
                    Face.Source.make({
                        data: SyntheticFont.build({
                            glyphs: BASE_GLYPHS,
                            tables: new Map([
                                ['lcar', lcar],
                                ['STAT', stat],
                                ['meta', meta],
                                ['name', names],
                            ]),
                        }),
                    }),
                );
                assert.deepStrictEqual(face.layout.ligatureCarets(face.font, 1), [0.25, 0.5]);
                assert.strictEqual(Option.getOrUndefined(face.fullName), 'あ');
                assert.deepStrictEqual(face.languages, { design: ['en', 'fa'], supported: ['Latn', 'Arab'] });
                assert.strictEqual(Option.getOrUndefined(face.stat.fallback), 'Fallback');
                assert.strictEqual(face.stat.values.length, 5);
                const [firstStat, secondStat, thirdStat, fourthStat, fifthStat] = face.stat.values;
                assert.isDefined(firstStat);
                assert.isDefined(secondStat);
                assert.isDefined(thirdStat);
                assert.isDefined(fourthStat);
                assert.isDefined(fifthStat);
                assert.strictEqual(firstStat.elidable, true);
                assert.deepStrictEqual(secondStat.values['wght'], { _tag: 'Range', min: 650, nominal: 700, max: 750 });
                assert.strictEqual(thirdStat.elidable, true);
                assert.deepStrictEqual(thirdStat.values['ital'], { _tag: 'Point', value: 0, linked: Option.some(1) });
                assert.deepStrictEqual(Record.keys(fourthStat.values), ['wght', 'ital']);
                assert.strictEqual(fifthStat.olderSibling, true);
                assert.strictEqual(Option.getOrUndefined(Variations.name(face, { wght: 400, ital: 0 })), 'Fallback');
                assert.strictEqual(Option.getOrUndefined(Variations.name(face, { wght: 700, ital: 1 })), 'Bold Italic');

                const interSfnt = yield* Effect.promise(() => woff2Decode(INTER_WOFF2));
                const longInter = SyntheticFont.withTables(
                    interSfnt,
                    new Map([
                        [
                            'name',
                            nameTable([
                                { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 1, data: utf16Be('InterLong') },
                                { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 2, data: utf16Be('Regular') },
                                { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 6, data: utf16Be('InterLong-Regular') },
                                { platformId: 3, encodingId: 1, languageId: 0x04_09, nameId: 25, data: utf16Be('A'.repeat(120)) },
                            ]),
                        ],
                    ]),
                );
                const truncated = yield* Face.open(Face.Source.make({ data: longInter }), Face.Instance.make({ variations: { wght: 512.25 } }));
                const spelled = Option.getOrThrow(truncated.postscriptName);
                assert.strictEqual(spelled.length, 127);
                assert.isTrue(spelled.endsWith('...'));

                const customInstance = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }), Face.Instance.make({ variations: { wght: 412.25 } }));
                const generatedName = Option.getOrThrow(customInstance.postscriptName);
                assert.isTrue(generatedName.endsWith('_412.25wght'));
                const reopened = yield* Face.open(Face.Source.make({ data: INTER_WOFF2, postscriptName: Option.some(generatedName) }));
                assert.strictEqual(reopened.weight, customInstance.weight);

                const unreadable = TypographyError.of({ _tag: 'Unreadable' }, 'bad.ttf');
                const unmapped = TypographyError.of({ _tag: 'Unmapped', characters: ['x'] }, 'probe');
                assert.strictEqual(unreadable[ErrorReporter.severity], 'Warn');
                assert.isFalse(unreadable[ErrorReporter.ignore]);
                assert.strictEqual(unmapped[ErrorReporter.severity], 'Info');
                assert.isTrue(unmapped[ErrorReporter.ignore]);
            }),
        );

        methods.effect(
            'opens variable WOFF2 faces with cache identity, rejects corrupt bytes and unknown selections, and checks NFC/presentation coverage',
            Effect.fnUntraced(function* () {
                const interA = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const interB = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                assert.strictEqual(interA, interB);
                assert.isAbove(interA.axes.length, 0);
                assert.isTrue(interA.covers('A'));
                assert.isTrue(interA.covers('e\u{0301}'));
                assert.isFalse(interA.covers('A', 'emoji'));
                assert.isAbove(interA.aspect('cap-height'), 0.5);
                assert.isAbove(interA.aspect('ex-height'), 0.3);

                const bad = yield* Effect.flip(Face.open(Face.Source.make({ data: Uint8Array.of(1, 2, 3, 4) })));
                assert.strictEqual(Option.liftPredicate(bad, Schema.is(TypographyError)).pipe(Option.getOrThrow).reason._tag, 'Unreadable');

                const missing = yield* Effect.flip(Face.open(Face.Source.make({ data: INTER_WOFF2, postscriptName: Option.some('NoSuchInstance-Bold') })));
                assert.isTrue(Schema.is(SearchError)(missing));

                const interClamped = Variations.resolve(interA, CharacterStyle.make({ weight: 1000 }));
                const interWght = interA.axes.find((axis) => axis.tag === 'wght');
                assert.isDefined(interWght);
                assert.strictEqual(interClamped['wght'], interWght.max);

                const flex = yield* Face.open(Face.Source.make({ data: GOOGLE_SANS_WOFF2 }));
                const resolved = Variations.resolve(flex, CharacterStyle.make({ weight: 700, width: 10, slope: { _tag: 'Oblique', angle: 12 }, size: 24 }));
                const wdthAxis = flex.axes.find((axis) => axis.tag === 'wdth');
                assert.isDefined(wdthAxis);
                assert.strictEqual(resolved['wdth'], wdthAxis.min);
                assert.isTrue(Option.isSome(Variations.name(flex, { wght: 400 })));
            }),
        );

        methods.effect(
            'selects and mixes CPAL palettes and paints COLRv0 and gzipped SVG glyphs',
            Effect.fnUntraced(function* () {
                const colorFace = yield* Face.open(Face.Source.make({ data: SyntheticFont.build({ glyphs: BASE_GLYPHS, color: true }) }));
                assert.strictEqual(colorFace.palettes.palettes.length, 2);
                const [firstEntry] = colorFace.palettes.select({ base: 0 });
                const [mixedEntry] = colorFace.palettes.select({
                    mix: [
                        { palette: { base: 0 }, weight: 0.5 },
                        { palette: { base: 1 }, weight: 0.5 },
                    ],
                });
                assert.isDefined(firstEntry);
                assert.isDefined(mixedEntry);
                assert.isFalse(mixedEntry.equals(firstEntry));

                const painted = yield* Paint.of(colorFace, 1, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
                assert.strictEqual(Option.getOrThrow(painted)._tag, 'Group');

                const gzSvg = gzipSync(ENCODER.encode('<svg xmlns="http://www.w3.org/2000/svg"><rect width="100" height="100"/></svg>'));
                const svgTable = SyntheticFont.concat([SyntheticFont.u16(0), SyntheticFont.u32(10), SyntheticFont.u32(0), SyntheticFont.u16(1), SyntheticFont.u16(1), SyntheticFont.u16(1), SyntheticFont.u32(14), SyntheticFont.u32(gzSvg.byteLength), gzSvg]);
                const svgFace = yield* Face.open(Face.Source.make({ data: SyntheticFont.build({ glyphs: BASE_GLYPHS, tables: new Map([['SVG ', svgTable]]) }) }));
                const svgPaint = yield* Paint.of(svgFace, 1, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
                assert.strictEqual(Option.getOrThrow(svgPaint)._tag, 'Transform');
                const nonePaint = yield* Paint.of(svgFace, 2, { foreground: Color.of(Color.gamuts.sRGB.space, [0, 0, 0]) });
                assert.isTrue(Option.isNone(nonePaint));
            }),
        );

        methods.effect(
            'matches CSS Fonts 4 FontStack families, solves FontFallback overrides, and evaluates CharacterSets and TypeScale',
            Effect.fnUntraced(function* () {
                const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
                const probe = yield* Face.open(Face.Source.make({ data: SyntheticFont.build({ glyphs: BASE_GLYPHS }) }));

                const stack = FontStack.of([probe], [inter]);
                const [firstMatch, secondMatch] = stack.match(CharacterStyle.make({ weight: 700, slope: { _tag: 'Oblique', angle: 14 } }));
                assert.isDefined(secondMatch);
                assert.isTrue(firstMatch.synthesis.bold);
                assert.strictEqual(Option.getOrUndefined(firstMatch.synthesis.slant), 14);
                assert.isFalse(secondMatch.synthesis.bold);

                const runs = stack.runs('Axyz', CharacterStyle.make({}));
                assert.strictEqual(runs.length, 2);
                const [firstRun, secondRun] = runs;
                assert.isDefined(firstRun);
                assert.isDefined(secondRun);
                assert.strictEqual(firstRun.face, probe);
                assert.strictEqual(secondRun.face, inter);
                assert.deepStrictEqual(stack.missing('A\u{10FFFD}', CharacterStyle.make({})), ['\u{10FFFD}']);

                const local = yield* Face.open(
                    Face.Source.make({
                        data: SyntheticFont.build({
                            family: 'FallbackProbe',
                            glyphs: [
                                { name: 'A', unicode: 0x41, advance: 300, right: 250, top: 700 },
                                { name: 'B', unicode: 0x42, advance: 450, right: 400, top: 700 },
                            ],
                        }),
                    }),
                );
                const fallback = yield* FontFallback.of(probe, local, { language: 'en', text: 'AB', size: 16 });
                assert.strictEqual(fallback.sizeAdjust, 1.6);
                const { ascender, descender, lineGap } = probe.metrics.extents.horizontal;
                assert.closeTo(fallback.ascentOverride * fallback.sizeAdjust, ascender, 1e-6);
                assert.closeTo(fallback.descentOverride * fallback.sizeAdjust, -descender, 1e-6);
                assert.closeTo(fallback.lineGapOverride * fallback.sizeAdjust, lineGap, 1e-6);

                const unmapped = yield* Effect.flip(FontFallback.of(inter, probe, { language: 'en', text: 'xyz', size: 16 }));
                assert.strictEqual(unmapped.reason._tag, 'Unmapped');

                const decodedSets = yield* CharacterSets.decode('Latin\tMissing\nU+0041\tU+10FFFD\n0x42\t\n');
                const { covered, missing } = decodedSets.coverage(probe);
                const coveredLatin = covered.sets['Latin'];
                const missingSet = missing.sets['Missing'];
                assert.isDefined(coveredLatin);
                assert.isDefined(missingSet);
                assert.deepStrictEqual([...coveredLatin], ['A', 'B']);
                assert.deepStrictEqual([...missingSet], ['\u{10FFFD}']);

                const exemplars = yield* CharacterSets.exemplars('en');
                const mainExemplars = exemplars.sets['main'];
                assert.isDefined(mainExemplars);
                assert.isTrue(mainExemplars.has('a'));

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
                assert.deepStrictEqual(
                    steps.map(({ step, size }) => ({ step, size })),
                    [
                        { step: -1, size: { min: 13.3333, max: 16 } },
                        { step: 0, size: { min: 16, max: 20 } },
                        { step: 1, size: { min: 19.2, max: 25 } },
                        { step: 2, size: { min: 23.04, max: 31.25 } },
                    ],
                );
                const [below, base] = steps;
                assert.isDefined(below);
                assert.isDefined(base);
                assert.strictEqual(below.leading.min, 1.6);
                assert.strictEqual(below.tracking.min, 0.01);
                assert.closeTo(base.leading.min, 1.5555555556, 1e-6);
                assert.closeTo(base.leading.max, 1.4666666667, 1e-6);
                assert.closeTo(base.tracking.min, 0.0066666667, 1e-6);
                assert.closeTo(base.tracking.max, 0, 1e-6);
            }),
        );
    });
});
