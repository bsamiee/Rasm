import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { Effect, Layer, Option, Struct } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);
const SUBSTITUTIONS = syntheticFont(
    {},
    {
        tables: {
            GSUB: [
                1,
                0,
                10,
                58,
                132,
                2,
                'grek',
                14,
                'latn',
                26,
                4,
                0,
                0,
                0xff_ff,
                1,
                0,
                4,
                0,
                0,
                0xff_ff,
                6,
                0,
                1,
                2,
                3,
                4,
                5,
                6,
                'lnum',
                38,
                'onum',
                44,
                'salt',
                50,
                'ss01',
                56,
                'ss02',
                62,
                'ss03',
                68,
                0,
                1,
                2,
                0,
                1,
                2,
                0,
                1,
                1,
                0,
                1,
                0,
                0,
                1,
                1,
                0,
                1,
                2,
                3,
                8,
                28,
                56,
                1,
                0,
                1,
                8,
                1,
                6,
                1,
                1,
                1,
                1,
                3,
                0,
                1,
                8,
                1,
                8,
                1,
                14,
                1,
                1,
                1,
                2,
                2,
                3,
                1,
                0,
                1,
                8,
                1,
                6,
                0xff_ff,
                1,
                1,
                2,
            ],
        },
    },
);
const BOUNDS_EXAMPLE = syntheticFont({}, { tables: { opbd: [1, 0, 0, 0, 0, 16, 24, 0, -50, 5, 55, -5, -10, 15, 0, 0], lcar: [1, 0, 0, 8, 1, 1, 16, 0, 2, 250, 500] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = (data: Uint8Array) => Face.open(Face.Source.make({ data }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Layout', (methods) => {
    methods.effect(
        'pairs registered exclusive features and stylistic sets sharing coverage as rivals',
        Effect.fnUntraced(function* () {
            const { layout } = yield* opened(SUBSTITUTIONS);
            assert.deepStrictEqual(layout.features.map(Struct.pick(['tag', 'rivals'])), [
                { tag: 'lnum', rivals: ['onum'] },
                { tag: 'onum', rivals: ['lnum'] },
                { tag: 'salt', rivals: [] },
                { tag: 'ss01', rivals: ['ss02'] },
                { tag: 'ss02', rivals: ['ss01'] },
                { tag: 'ss03', rivals: [] },
            ]);
        }),
    );

    methods.effect(
        'lists the GSUB default language system features of each script',
        Effect.fnUntraced(function* () {
            const { layout } = yield* opened(SUBSTITUTIONS);
            assert.deepStrictEqual(layout.languageSystems, [
                { table: 'GSUB', script: 'grek', language: Option.none(), features: ['lnum'] },
                { table: 'GSUB', script: 'latn', language: Option.none(), features: ['lnum', 'onum', 'salt', 'ss01', 'ss02', 'ss03'] },
            ]);
        }),
    );

    methods.effect.each([
        { features: { ss01: 1 }, settings: { ss02: null, ss01: 1 } },
        { features: { ss01: 0 }, settings: { ss01: 0 } },
        { features: { onum: 1, ss03: 1 }, settings: { lnum: null, onum: 1, ss03: 1 } },
        { features: { lnum: 1, onum: 1 }, settings: { lnum: 1, onum: 1 } },
        { features: { tnum: 1 }, settings: { tnum: 1 } },
    ] as const)(
        'unsets the rivals of each enabled feature in $features unless the caller sets them',
        Effect.fnUntraced(function* ({ features, settings }) {
            assert.deepStrictEqual((yield* opened(SUBSTITUTIONS)).layout.exclusive(features), settings);
        }),
    );

    methods.effect.each([
        { tag: 'salt', glyph: 1, variants: [2, 3], covered: true },
        { tag: 'salt', glyph: 2, variants: [], covered: false },
        { tag: 'ss01', glyph: 1, variants: [2], covered: true },
        { tag: 'ss03', glyph: 2, variants: [1], covered: true },
        { tag: 'ss03', glyph: 1, variants: [], covered: false },
        { tag: 'liga', glyph: 1, variants: [], covered: false },
    ] as const)(
        'offers glyph $glyph the $tag alternates $variants',
        Effect.fnUntraced(function* ({ tag, glyph, variants, covered }) {
            const { layout } = yield* opened(SUBSTITUTIONS);
            assert.deepStrictEqual([layout.variants(tag, glyph), layout.covers(tag, glyph)], [variants, covered]);
        }),
    );

    methods.effect.each([
        { tag: 'ss01', script: 'Latn', supported: true },
        { tag: 'ss01', script: 'Grek', supported: false },
        { tag: 'lnum', script: 'Grek', supported: true },
        { tag: 'ss01', script: 'Cyrl', supported: true },
    ] as const)(
        'answers $supported for $tag in script $script, an absent script falling back to latn as HarfBuzz does',
        Effect.fnUntraced(function* ({ tag, script, supported }) {
            assert.strictEqual((yield* opened(SUBSTITUTIONS)).layout.supports(tag, script), supported);
        }),
    );

    methods.effect.each([
        { format: 0, lookup: [0, 0, 16, 0, 0] },
        { format: 2, lookup: [2, 6, 1, 6, 0, 0, 1, 1, 24] },
        { format: 4, lookup: [4, 6, 1, 6, 0, 0, 1, 1, 18, 26] },
        { format: 6, lookup: [6, 4, 1, 4, 0, 0, 1, 22] },
        { format: 8, lookup: [8, 1, 1, 14] },
        { format: 10, lookup: [10, 2, 1, 1, 16] },
    ] as const)(
        'reads opbd distances through an AAT lookup of format $format as em-relative outward bounds',
        Effect.fnUntraced(function* ({ lookup }) {
            const face = yield* opened(syntheticFont({}, { tables: { opbd: [1, 0, 0, ...lookup, -50, 5, 55, -5] } }));
            assert.deepStrictEqual([face.layout.opticalBound(face.font, 1, 'left'), face.layout.opticalBound(face.font, 1, 'right')], [Option.some(-50 / 1000), Option.some(-55 / 1000)]);
        }),
    );

    methods.effect.each([
        { glyph: 1, side: 'left', bound: Option.some(-50 / 1000) },
        { glyph: 1, side: 'right', bound: Option.some(-55 / 1000) },
        { glyph: 2, side: 'left', bound: Option.some(-10 / 1000) },
        { glyph: 2, side: 'right', bound: Option.some(0) },
        { glyph: 3, side: 'left', bound: Option.some(0) },
    ] as const)(
        "reads the $side bound of glyph $glyph from Apple's opbd example, a zero distance holding the edge",
        Effect.fnUntraced(function* ({ glyph, side, bound }) {
            const face = yield* opened(BOUNDS_EXAMPLE);
            assert.deepStrictEqual(face.layout.opticalBound(face.font, glyph, side), bound);
        }),
    );

    methods.effect(
        'reports no optical bound for a face lacking opbd and lfbd or rtbd',
        Effect.fnUntraced(function* () {
            const face = yield* opened(syntheticFont());
            assert.deepStrictEqual([face.layout.opticalBound(face.font, 1, 'left'), face.layout.opticalBound(face.font, 1, 'right')], [Option.none(), Option.none()]);
        }),
    );

    methods.effect.each([
        { glyph: 1, carets: [250 / 1000, 500 / 1000] },
        { glyph: 2, carets: [] },
    ] as const)(
        'reads the lcar ligature carets of glyph $glyph as em-relative offsets $carets',
        Effect.fnUntraced(function* ({ glyph, carets }, testContext) {
            const face = yield* opened(BOUNDS_EXAMPLE);

            testContext.expect(face.layout.ligatureCarets(face.font, glyph)).toStrictEqual(carets);
        }),
    );
});
