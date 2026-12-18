import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Formula } from '@rasm/typography/composition/formula';
import { TypographyError } from '@rasm/typography/errors';
import { Face } from '@rasm/typography/font/face';
import { MathTable } from '@rasm/typography/font/math';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Effect, Layer, Option, Schema, Array } from 'effect';
import { Digest } from 'effect/crypto';
import { MathConstant } from 'harfbuzzjs/constants';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Formula', (methods) => {
    methods.effect(
        'lays out fractions, superscripts, and radicals with scaled rules and rejects unmapped characters',
        Effect.fnUntraced(function* () {
            const entries: readonly (readonly [keyof typeof MathConstant, number])[] = [
                ['SCRIPT_PERCENT_SCALE_DOWN', 70],
                ['SCRIPT_SCRIPT_PERCENT_SCALE_DOWN', 50],
                ['AXIS_HEIGHT', 250],
                ['FRACTION_NUMERATOR_DISPLAY_STYLE_SHIFT_UP', 550],
                ['FRACTION_DENOMINATOR_DISPLAY_STYLE_SHIFT_DOWN', 500],
                ['FRACTION_NUM_DISPLAY_STYLE_GAP_MIN', 100],
                ['FRACTION_DENOM_DISPLAY_STYLE_GAP_MIN', 100],
                ['FRACTION_RULE_THICKNESS', 40],
                ['RADICAL_VERTICAL_GAP', 60],
                ['RADICAL_DISPLAY_STYLE_VERTICAL_GAP', 80],
                ['RADICAL_RULE_THICKNESS', 50],
                ['RADICAL_EXTRA_ASCENDER', 50],
            ];
            const placed = new Map(entries.map(([key, value]) => [Math.max(MathConstant[key], 2 * MathConstant[key] - 4), value]));
            const mathData = syntheticFont(
                {
                    family: 'MathProbe',
                    glyphs: [
                        { name: 'a', unicode: 0x61, advance: 500, right: 450, top: 500 },
                        { name: 'b', unicode: 0x62, advance: 500, right: 450, top: 700 },
                        { name: 'x', unicode: 0x78, advance: 500, right: 450, top: 500 },
                        { name: 'mathItalicX', unicode: 0x1_d4_65, advance: 520, right: 460, top: 500 },
                        { name: 'mathItalicA', unicode: 0x1_d4_4e, advance: 520, right: 460, top: 500 },
                        { name: 'mathItalicB', unicode: 0x1_d4_4f, advance: 520, right: 460, top: 700 },
                        { name: 'two', unicode: 0x32, advance: 500, right: 450, top: 700 },
                        { name: 'plus', unicode: 0x2b, advance: 600, right: 500, top: 500 },
                        { name: 'radical', unicode: 0x22_1a, advance: 600, right: 550, top: 800 },
                    ],
                },
                { tables: { MATH: [1, 0, 10, 0, 0, ...Array.makeBy(107, (at) => placed.get(at) ?? 0)] } },
            );
            const mathFace = yield* Face.open(Face.Source.make({ data: mathData }));
            const mathTable = Option.getOrThrow(MathTable.of(mathFace));

            const formula = yield* Formula.of(
                Formula.Element.Mfrac({
                    numerator: Formula.Element.Msup({ base: Formula.Element.Mi({ text: 'x' }), sup: Formula.Element.Mn({ text: '2' }) }),
                    denominator: Formula.Element.Msqrt({ base: Formula.Element.Mrow({ children: [Formula.Element.Mi({ text: 'a' }), Formula.Element.Mo({ text: '+', attributes: {} }), Formula.Element.Mi({ text: 'b' })] }) }),
                    thickness: Option.none(),
                }),
                mathTable,
                { style: CharacterStyle.make({ size: 20 }), display: 'block' },
            );
            assert.isAbove(formula.width, 0);
            assert.strictEqual(formula.glyphs.length, 6);
            assert.strictEqual(formula.rules.length, 2);
            const [radicalRule, fractionRule] = formula.rules;
            assert.isDefined(radicalRule);
            assert.isDefined(fractionRule);
            assert.closeTo(radicalRule.height, 1, 1e-6);
            assert.closeTo(fractionRule.height, 0.8, 1e-6);

            const missingFormula = yield* Effect.flip(Formula.of(Formula.Element.Mtext({ text: '\u{10FFFD}' }), mathTable, { style: CharacterStyle.make({ size: 20 }) }));
            assert.isTrue(Schema.is(TypographyError)(missingFormula));
            assert.strictEqual(missingFormula.reason._tag, 'Unmapped');
        }),
    );
});
