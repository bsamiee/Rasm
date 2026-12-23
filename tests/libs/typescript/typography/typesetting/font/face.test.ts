import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { SearchError } from '@rasm/search/errors';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { TypographyError } from '@rasm/typography/errors';
import { Face } from '@rasm/typography/font/face';
import { Array, Effect, ErrorReporter, Layer, Option, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { woff2Decode } from 'woff-lib/decode';

// --- [FIXTURES] ------------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(64), Digest.layerWebCrypto);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Face table decoding and opening', (methods) => {
    methods.effect.each([
        { label: 'installable', fsType: 0x00_00, expected: { permission: 'installable', subsetting: true, outlines: true } },
        { label: 'editable + no subsetting', fsType: 0x01_08, expected: { permission: 'editable', subsetting: false, outlines: true } },
        { label: 'preview + bitmap only', fsType: 0x02_04, expected: { permission: 'preview', subsetting: true, outlines: false } },
        { label: 'restricted', fsType: 0x00_02, expected: { permission: 'restricted', subsetting: true, outlines: true } },
    ] as const)(
        'decodes OS/2 fsType flags and typo metrics for $label through Face.open',
        Effect.fnUntraced(function* ({ fsType, expected }) {
            const face = yield* Face.open(Face.Source.make({ data: syntheticFont({}, { tables: { 'OS/2': Array.makeBy(39, (at) => ({ 4: fsType, 34: 760, 35: -240 })[at] ?? 0) } }) }));
            assert.deepStrictEqual(Option.getOrUndefined(face.embedding), expected);
            assert.deepStrictEqual(Option.getOrUndefined(face.metrics.extents.typo), { ascender: 0.76, descender: -0.24 });
        }),
    );

    methods.effect(
        'parses STAT formats 1-4 with fallback, meta dlng/slng, Mac Shift_JIS names, and Adobe TN#5902 >127-char truncation',
        Effect.fnUntraced(function* () {
            const face = yield* Face.open(
                Face.Source.make({
                    data: syntheticFont(
                        {},
                        {
                            names: { 1: 'TablesProbe', 2: 'Regular', 6: 'TablesProbe-Regular', 256: 'Weight', 257: 'Italic', 260: 'Regular', 261: 'Bold', 262: 'Roman', 263: 'Bold Italic', 264: 'Light', 299: 'Fallback' },
                            tables: {
                                STAT: [1, 1, 8, 2, 0, 20, 5, 0, 36, 299, 'wght', 256, 0, 'ital', 257, 1, 10, 22, 42, 58, 78, 1, 0, 2, 260, 400, 0, 2, 0, 0, 261, 700, 0, 650, 0, 750, 0, 3, 1, 2, 262, 0, 0, 1, 0, 4, 2, 0, 263, 0, 700, 0, 1, 1, 0, 1, 0, 1, 264, 300, 0],
                                meta: [0, 1, 0, 0, 0, 40, 0, 2, 'dlng', 0, 40, 0, 6, 'slng', 0, 46, 0, 10, 'en, fa', 'Latn, Arab'],
                            },
                        },
                    ),
                }),
            );
            const japanese = yield* Face.open(Face.Source.make({ data: syntheticFont({}, { tables: { name: [0, 1, 18, 1, 1, 11, 4, 2, 0, Uint8Array.of(0x82, 0xa0)] } }) }));
            assert.strictEqual(Option.getOrUndefined(japanese.fullName), 'あ');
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

            const interSfnt = yield* Effect.promise(() => woff2Decode(INTER_WOFF2));
            const longInter = syntheticFont(interSfnt, { names: { 1: 'InterLong', 2: 'Regular', 6: 'InterLong-Regular', 25: 'A'.repeat(120) } });
            const truncated = yield* Face.open(Face.Source.make({ data: longInter }), Face.Instance.make({ variations: { wght: 512.25 } }));
            const spelled = Option.getOrThrow(truncated.postscriptName);
            assert.strictEqual(spelled.length, 127);
            assert.isTrue(spelled.endsWith('...'));

            const customInstance = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }), Face.Instance.make({ variations: { wght: 412.25 } }));
            const generatedName = Option.getOrThrow(customInstance.postscriptName);
            assert.isTrue(generatedName.endsWith('_412.25wght'));
            const reopened = yield* Face.open(Face.Source.make({ data: INTER_WOFF2, postscriptName: Option.some(generatedName) }));
            assert.strictEqual(reopened.weight, customInstance.weight);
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
            const unreadable = yield* Option.liftPredicate(bad, Schema.is(TypographyError)).pipe(Effect.fromOption);
            assert.deepStrictEqual([unreadable.reason._tag, unreadable[ErrorReporter.severity], unreadable[ErrorReporter.ignore]], ['Unreadable', 'Warn', false]);

            const missing = yield* Effect.flip(Face.open(Face.Source.make({ data: INTER_WOFF2, postscriptName: Option.some('NoSuchInstance-Bold') })));
            assert.isTrue(Schema.is(SearchError)(missing));
        }),
    );
});
