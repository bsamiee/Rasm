import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { MathTable } from '@rasm/typography/font/math';
import { Array, Effect, Layer, Option, Record } from 'effect';
import { Digest } from 'effect/crypto';
import { MathConstant } from 'harfbuzzjs/constants';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(8), Digest.layerWebCrypto);
const GLYPHS = [
    { name: 'arrow', unicode: 0x21_92, advance: 1000, left: 50, right: 950, bottom: 200, top: 300 },
    { name: 'arrow.size1', unicode: 0xe0_00, advance: 2000, right: 1800, bottom: 200, top: 300 },
    { name: 'arrow.start', unicode: 0xe0_01, advance: 600, right: 600, bottom: -100, top: 500 },
    { name: 'arrow.extender', unicode: 0xe0_02, advance: 400, right: 400, top: 300 },
    { name: 'arrow.end', unicode: 0xe0_03, advance: 600, right: 600, bottom: -50, top: 450 },
    { name: 'bar', unicode: 0x7c, advance: 200, right: 100, bottom: -200, top: 800 },
    { name: 'bar.bottom', unicode: 0xe0_04, advance: 200, right: 100, bottom: -200, top: 400 },
    { name: 'bar.extender', unicode: 0xe0_05, advance: 200, right: 100, top: 400 },
    { name: 'bar.top', unicode: 0xe0_06, advance: 200, right: 100, top: 600 },
];
const GLYPH_INFO = [8, 22, 0, 36, 8, 1, 35, 0, 1, 1, 6, 8, 1, 420, 0, 1, 1, 1, 12, 1, 18, 0, 32, 0, 1, 1, 6, 1, 300, 0, -20, 0, -60, 0, 1, 100, 0, 10, 0, 40, 0];
const VARIANTS = [
    50, 14, 20, 1, 1, 26, 66,
    1, 1, 6,
    1, 1, 1,
    4, 0, 15, 0, 3, 7, 100, 100, 600, 0, 8, 100, 100, 400, 1, 9, 100, 100, 600, 0,
    8, 1, 2, 2000, 30, 0, 3, 3, 100, 100, 600, 0, 4, 100, 100, 400, 1, 5, 100, 100, 600, 0,
];
const STATED = new Map([[0, 80], [1, 60], [2, 1300], [3, 1500], [6, 250], [72, 40], [104, -280], [106, 60]]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const table = (constants: ReadonlyMap<number, number>) =>
    Face.open(Face.Source.make({ data: syntheticFont({ family: 'Stretchy', glyphs: GLYPHS }, { tables: { MATH: [1, 0, 10, 224, 306, ...Array.makeBy(107, (word) => constants.get(word) ?? 0), ...GLYPH_INFO, ...VARIANTS] } }) })).pipe(
        Effect.flatMap((face) => Effect.fromOption(MathTable.of(face))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('MathTable', (methods) => {
    methods.effect(
        'reads no math table from a face lacking MATH',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(MathTable.of(yield* Face.open(Face.Source.make({ data: syntheticFont() }))), Option.none());
        }),
    );

    methods.effect.each([
        {
            stated: STATED,
            constants: { SCRIPT_PERCENT_SCALE_DOWN: 0.8, SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: 0.6, DELIMITED_SUB_FORMULA_MIN_HEIGHT: 1.3, DISPLAY_OPERATOR_MIN_HEIGHT: 1.5, AXIS_HEIGHT: 0.25, FRACTION_RULE_THICKNESS: 0.04, RADICAL_KERN_AFTER_DEGREE: -0.28, RADICAL_DEGREE_BOTTOM_RAISE_PERCENT: 0.6 },
        },
        { stated: new Map(), constants: { SCRIPT_PERCENT_SCALE_DOWN: 0.71, SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: 0.5041 } },
    ] as const)(
        'reads MATH constants as em fractions and percents as ratios, null script percents falling back to MathML Core $constants.SCRIPT_PERCENT_SCALE_DOWN',
        Effect.fnUntraced(function* ({ stated, constants }) {
            assert.deepStrictEqual((yield* table(stated)).constants, { ...Record.map(MathConstant, () => 0), ...constants });
        }),
    );

    methods.effect.each([
        { glyph: 6, italicCorrection: 0.035, topAccent: 0.1 },
        { glyph: 1, italicCorrection: 0, topAccent: 0.42 },
    ] as const)(
        'reads glyph $glyph italic correction $italicCorrection and top accent attachment $topAccent, absent attachment falling back to half the advance',
        Effect.fnUntraced(function* ({ glyph, italicCorrection, topAccent }) {
            const math = yield* table(STATED);
            assert.deepStrictEqual([math.italicCorrection(glyph), math.topAccent(glyph)], [italicCorrection, topAccent]);
        }),
    );

    methods.effect.each([
        { glyph: 6, corner: 'TOP_RIGHT', height: 0.2, kern: -0.02 },
        { glyph: 6, corner: 'TOP_RIGHT', height: 0.2996, kern: -0.02 },
        { glyph: 6, corner: 'TOP_RIGHT', height: 0.3, kern: -0.06 },
        { glyph: 6, corner: 'TOP_RIGHT', height: 0.5, kern: -0.06 },
        { glyph: 6, corner: 'BOTTOM_RIGHT', height: 0.05, kern: 0.01 },
        { glyph: 6, corner: 'BOTTOM_RIGHT', height: 0.2, kern: 0.04 },
        { glyph: 6, corner: 'TOP_LEFT', height: 0.2, kern: 0 },
        { glyph: 1, corner: 'TOP_RIGHT', height: 0.2, kern: 0 },
    ] as const)(
        'kerns glyph $glyph at its $corner corner by $kern at height $height, a height reaching a correction height taking the next kern',
        Effect.fnUntraced(function* ({ glyph, corner, height, kern }) {
            assert.strictEqual((yield* table(STATED)).kern(glyph, corner, height), kern);
        }),
    );

    methods.effect.each([
        { size: 0.95, glyph: 1, advance: 1 },
        { size: 1, glyph: 1, advance: 1 },
        { size: 1.001, glyph: 2, advance: 2 },
        { size: 1.9, glyph: 2, advance: 2 },
        { size: 2, glyph: 2, advance: 2 },
    ] as const)(
        'stretches the arrow to size $size with glyph $glyph, measuring the base by advance width and variants by advance measurement',
        Effect.fnUntraced(function* ({ size, glyph, advance }) {
            assert.deepStrictEqual((yield* table(STATED)).stretch(1, 'horizontal', size), { glyphs: [{ glyph, offset: 0 }], advance, ascent: 0.3, descent: -0.2, italicCorrection: 0 });
        }),
    );

    methods.effect.each([
        {
            glyph: 1,
            axis: 'horizontal',
            size: 3.04,
            stretched: {
                glyphs: [{ glyph: 3, offset: 0 }, ...[0.52, 0.84, 1.16, 1.48, 1.8, 2.12].map((offset) => ({ glyph: 4, offset })), { glyph: 5, offset: 2.44 }],
                advance: 3.04,
                ascent: 0.5,
                descent: 0.1,
                italicCorrection: 0.03,
            },
        },
        {
            glyph: 6,
            axis: 'vertical',
            size: 3.04,
            stretched: {
                glyphs: [{ glyph: 7, offset: 0.2 }, ...[0.52, 0.84, 1.16, 1.48, 1.8, 2.12].map((offset) => ({ glyph: 8, offset })), { glyph: 9, offset: 2.44 }],
                advance: 0.2,
                ascent: 3.04,
                descent: 0,
                italicCorrection: 0.015,
            },
        },
        { glyph: 6, axis: 'vertical', size: 1, stretched: { glyphs: [{ glyph: 6, offset: 0 }], advance: 0.2, ascent: 0.8, descent: 0.2, italicCorrection: 0.035 } },
        { glyph: 6, axis: 'horizontal', size: 3, stretched: { glyphs: [{ glyph: 6, offset: 0 }], advance: 0.2, ascent: 0.8, descent: 0.2, italicCorrection: 0.035 } },
    ] as const)(
        'stretches glyph $glyph $axis to size $size by the MathML Core assembly of r_min extenders at an even overlap, keeping the base without one',
        Effect.fnUntraced(function* ({ glyph, axis, size, stretched }) {
            assert.deepStrictEqual((yield* table(STATED)).stretch(glyph, axis, size), stretched);
        }),
    );
});
