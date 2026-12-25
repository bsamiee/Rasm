import { assert, it } from '@effect/vitest';
import { MathConstant } from '@rasm/harfbuzz/types';
import { sampleFont } from '@rasm/testing/sample-font';
import { formula } from '@rasm/typesetting/composition/formula';
import { Drawing } from '@rasm/typesetting/drawing';
import { FontLoader } from '@rasm/typesetting/font/loader';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Order, Record } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const MATH_CONSTANTS: Partial<Record.ReadonlyRecord<keyof typeof MathConstant, number>> = {
    SCRIPT_PERCENT_SCALE_DOWN: 50,
    SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: 25,
    AXIS_HEIGHT: 250,
    SUBSCRIPT_SHIFT_DOWN: 250,
    SUBSCRIPT_TOP_MAX: 250,
    SUBSCRIPT_BASELINE_DROP_MIN: 125,
    SUPERSCRIPT_SHIFT_UP: 375,
    SUPERSCRIPT_BOTTOM_MIN: 125,
    SUPERSCRIPT_BASELINE_DROP_MAX: 250,
    SUB_SUPERSCRIPT_GAP_MIN: 1000,
    SUPERSCRIPT_BOTTOM_MAX_WITH_SUBSCRIPT: 500,
    SPACE_AFTER_SCRIPT: 125,
    STACK_TOP_DISPLAY_STYLE_SHIFT_UP: 750,
    STACK_BOTTOM_DISPLAY_STYLE_SHIFT_DOWN: 625,
    STACK_DISPLAY_STYLE_GAP_MIN: 1000,
    FRACTION_NUMERATOR_SHIFT_UP: 500,
    FRACTION_NUMERATOR_DISPLAY_STYLE_SHIFT_UP: 750,
    FRACTION_DENOMINATOR_SHIFT_DOWN: 500,
    FRACTION_DENOMINATOR_DISPLAY_STYLE_SHIFT_DOWN: 625,
    FRACTION_NUMERATOR_GAP_MIN: 250,
    FRACTION_NUM_DISPLAY_STYLE_GAP_MIN: 125,
    FRACTION_RULE_THICKNESS: 125,
    FRACTION_DENOMINATOR_GAP_MIN: 250,
    FRACTION_DENOM_DISPLAY_STYLE_GAP_MIN: 125,
    RADICAL_VERTICAL_GAP: 125,
    RADICAL_DISPLAY_STYLE_VERTICAL_GAP: 250,
    RADICAL_RULE_THICKNESS: 125,
    RADICAL_EXTRA_ASCENDER: 125,
};
const MATH_FONT = sampleFont({
    glyphs: [
        { name: 'italicX', unicode: 0x1_d4_65, advance: 500, right: 500, top: 500, bottom: -125 },
        { name: 'italicB', unicode: 0x1_d4_4f, advance: 500, right: 500, top: 875, bottom: -125 },
        { name: 'one', unicode: 0x31, advance: 375, right: 375, top: 750, bottom: -125 },
        { name: 'two', unicode: 0x32, advance: 500, right: 500, top: 625, bottom: -125 },
        { name: 'plus', unicode: 0x2b, advance: 750, right: 750, top: 625, bottom: 125 },
        { name: 'radical', unicode: 0x22_1a, advance: 750, right: 750, top: 875, bottom: -125 },
    ],
    tables: { MATH: [1, 0, 10, 0, 0, ...Record.toEntries(MathConstant).flatMap(([name, index]) => (index <= MathConstant.DISPLAY_OPERATOR_MIN_HEIGHT || index === MathConstant.RADICAL_DEGREE_BOTTOM_RAISE_PERCENT ? [MATH_CONSTANTS[name] ?? 0] : [MATH_CONSTANTS[name] ?? 0, 0]))] },
});
const MATH_FACE = FontLoader.use((loader) => loader.open(MATH_FONT));
const POSITION_ORDER = Order.Struct({ x: Order.Number, y: Order.Number });

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(FontLoader.layer, { excludeTestServices: true })('formula', (methods) => {
    methods.effect.each([
        {
            layout: 'a display fraction',
            mathml: '<mfrac><mn>2</mn><mn>1</mn></mfrac>',
            expected: {
                width: 4,
                ascent: 11,
                descent: 6.5,
                rules: [Box.make({ x: 0, y: 1.5, width: 4, height: 1 })],
                glyphs: [
                    { glyph: 4, x: 0, y: 6, size: 8 },
                    { glyph: 3, x: 0.5, y: -5.5, size: 8 },
                ],
            },
        },
        {
            layout: 'an inline fraction',
            mathml: '<mfrac><mn>2</mn><mn>1</mn></mfrac>',
            display: 'inline' as const,
            expected: {
                width: 2,
                ascent: 7.5,
                descent: 4.5,
                rules: [Box.make({ x: 0, y: 1.5, width: 2, height: 1 })],
                glyphs: [
                    { glyph: 4, x: 0, y: 5, size: 4 },
                    { glyph: 3, x: 0.25, y: -4, size: 4 },
                ],
            },
        },
        {
            layout: 'a display stack of zero line thickness',
            mathml: '<mfrac linethickness="0"><mn>2</mn><mn>1</mn></mfrac>',
            expected: {
                width: 4,
                ascent: 13,
                descent: 8,
                glyphs: [
                    { glyph: 4, x: 0, y: 8, size: 8 },
                    { glyph: 3, x: 0.5, y: -7, size: 8 },
                ],
            },
        },
        {
            layout: 'a superscript raised by its minimum shift',
            mathml: '<msup><mi>x</mi><mn>2</mn></msup>',
            expected: {
                width: 7,
                ascent: 5.5,
                descent: 1,
                glyphs: [
                    { glyph: 1, x: 0, y: 0, size: 8 },
                    { glyph: 4, x: 4, y: 3, size: 4 },
                ],
            },
        },
        {
            layout: 'a superscript raised to clear a tall base',
            mathml: '<msup><mi>b</mi><mn>2</mn></msup>',
            expected: {
                width: 7,
                ascent: 7.5,
                descent: 1,
                glyphs: [
                    { glyph: 2, x: 0, y: 0, size: 8 },
                    { glyph: 4, x: 4, y: 5, size: 4 },
                ],
            },
        },
        {
            layout: 'a subscript and superscript pushed apart to their minimum gap',
            mathml: '<msubsup><mi>x</mi><mn>1</mn><mn>2</mn></msubsup>',
            expected: {
                width: 7,
                ascent: 7,
                descent: 7.5,
                glyphs: [
                    { glyph: 1, x: 0, y: 0, size: 8 },
                    { glyph: 3, x: 4, y: -7, size: 4 },
                    { glyph: 4, x: 4, y: 4.5, size: 4 },
                ],
            },
        },
        {
            layout: 'a display square root',
            mathml: '<msqrt><mi>x</mi></msqrt>',
            expected: {
                width: 10,
                ascent: 8,
                descent: 1,
                rules: [Box.make({ x: 6, y: 6, width: 4, height: 1 })],
                glyphs: [
                    { glyph: 6, x: 0, y: 0, size: 8 },
                    { glyph: 1, x: 6, y: 0, size: 8 },
                ],
            },
        },
        {
            layout: 'an inline square root',
            mathml: '<msqrt><mi>x</mi></msqrt>',
            display: 'inline' as const,
            expected: {
                width: 10,
                ascent: 7,
                descent: 2,
                rules: [Box.make({ x: 6, y: 5, width: 4, height: 1 })],
                glyphs: [
                    { glyph: 6, x: 0, y: -1, size: 8 },
                    { glyph: 1, x: 6, y: 0, size: 8 },
                ],
            },
        },
        {
            layout: 'an infix operator with medium math space on each side',
            mathml: '<mrow><mi>x</mi><mo>+</mo><mn>1</mn></mrow>',
            size: 18,
            expected: {
                width: 37.25,
                ascent: 13.5,
                descent: 2.25,
                glyphs: [
                    { glyph: 1, x: 0, y: 0, size: 18 },
                    { glyph: 5, x: 13, y: 0, size: 18 },
                    { glyph: 3, x: 30.5, y: 0, size: 18 },
                ],
            },
        },
        {
            layout: 'a prefix operator with no space',
            mathml: '<mrow><mo>+</mo><mn>1</mn></mrow>',
            size: 18,
            expected: {
                width: 20.25,
                ascent: 13.5,
                descent: 2.25,
                glyphs: [
                    { glyph: 5, x: 0, y: 0, size: 18 },
                    { glyph: 3, x: 13.5, y: 0, size: 18 },
                ],
            },
        },
        {
            layout: 'a prefix operator after a space-like element',
            mathml: '<mrow><mspace width="0.5em"/><mo>+</mo><mn>1</mn></mrow>',
            size: 18,
            expected: {
                width: 29.25,
                ascent: 13.5,
                descent: 2.25,
                glyphs: [
                    { glyph: 5, x: 9, y: 0, size: 18 },
                    { glyph: 3, x: 22.5, y: 0, size: 18 },
                ],
            },
        },
        { layout: 'a phantom that keeps its box and draws nothing', mathml: '<mrow><mphantom><mn>2</mn></mphantom><mn>1</mn></mrow>', expected: { width: 7, ascent: 6, descent: 1, glyphs: [{ glyph: 3, x: 4, y: 0, size: 8 }] } },
    ])(
        'lays out $layout from the MATH table constants',
        Effect.fnUntraced(function* ({ mathml, display = 'block' as const, size = 8, expected }, testContext) {
            const { width, ascent, descent, drawing } = yield* formula(mathml, yield* MATH_FACE, { character: { size }, display });
            const glyphs = drawing.items.filter(Drawing.Item.$is('Glyphs')).flatMap((item) => item.glyphs.map(({ glyph, x, y, scale }) => ({ glyph, x, y, size: scale.x })));
            const rules = drawing.items.filter(Drawing.Item.$is('Rule')).map(({ box }) => box);
            testContext.expect({ width, ascent, descent, rules, glyphs: Array.sort(glyphs, POSITION_ORDER) }).toStrictEqual({ rules: [], ...expected });
        }),
    );

    methods.effect(
        'refuses a formula holding characters the face lacks and names each one once',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(formula('<mrow><mtext>\u{10FFFD}</mtext><mi>x</mi><mtext>\u{10FFFC}\u{10FFFD}</mtext></mrow>', yield* MATH_FACE));

            assert.deepStrictEqual(failure.reason, { _tag: 'Unmapped', characters: ['\u{10FFFD}', '\u{10FFFC}'] });
        }),
    );

    methods.effect.each([
        { refused: 'an unknown element', mathml: '<mrow><mi>x</mi><mfraction><mn>1</mn><mn>2</mn></mfraction></mrow>', subject: '<mfraction> of 2 children' },
        { refused: 'a fraction of one part', mathml: '<mfrac><mn>1</mn></mfrac>', subject: '<mfrac> of 1 children' },
        { refused: 'a length without a unit', mathml: '<mspace width="wide"/>', subject: 'width="wide" of <mspace>' },
    ])(
        'refuses $refused by name in place of drawing something else',
        Effect.fnUntraced(function* ({ mathml, subject }) {
            const failure = yield* Effect.flip(formula(mathml, yield* MATH_FACE));
            assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Unsupported', subject]);
        }),
    );
});
