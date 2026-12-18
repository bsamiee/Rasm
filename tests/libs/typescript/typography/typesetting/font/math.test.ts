import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { syntheticFont } from '@rasm/testing/synthetic-font';
import { Face } from '@rasm/typography/font/face';
import { MathTable } from '@rasm/typography/font/math';
import { Effect, Layer, Option, Array } from 'effect';
import { Digest } from 'effect/crypto';
import { MathConstant } from 'harfbuzzjs/constants';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTER_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(32), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('MathTable', (methods) => {
    methods.effect(
        'returns none for non-math faces and scales MATH constants into em units',
        Effect.fnUntraced(function* () {
            const inter = yield* Face.open(Face.Source.make({ data: INTER_WOFF2 }));
            assert.isTrue(Option.isNone(MathTable.of(inter)));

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
            const mathData = syntheticFont({ family: 'MathProbe', glyphs: [{ name: 'a', unicode: 0x61, advance: 500, right: 450, top: 500 }] }, { tables: { MATH: [1, 0, 10, 0, 0, ...Array.makeBy(107, (at) => placed.get(at) ?? 0)] } });
            const mathFace = yield* Face.open(Face.Source.make({ data: mathData }));
            const mathTable = Option.getOrThrow(MathTable.of(mathFace));
            assert.closeTo(mathTable.constants.SCRIPT_PERCENT_SCALE_DOWN, 0.7, 1e-6);
            assert.closeTo(mathTable.constants.AXIS_HEIGHT, 0.25, 1e-6);
            assert.closeTo(mathTable.constants.FRACTION_RULE_THICKNESS, 0.04, 1e-6);
            assert.closeTo(mathTable.constants.RADICAL_RULE_THICKNESS, 0.05, 1e-6);
        }),
    );
});
