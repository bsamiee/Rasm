import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Palette } from '@rasm/color/theme/palette';
import { spaces } from 'colorjs.io/fn';
import { Array } from 'effect';
import { deviations } from '#/deviations';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Palette, () => {
    it.each([
        { rule: Palette.Harmony.cases.Complementary.make({}), hues: [60, 240] },
        { rule: Palette.Harmony.cases.Triadic.make({}), hues: [60, 180, 300] },
        { rule: Palette.Harmony.cases.Analogous.make({ angle: 30 }), hues: [30, 60, 90] },
        { rule: Palette.Harmony.cases.SplitComplementary.make({ angle: 30 }), hues: [60, 210, 270] },
    ])('turns the hue of a seed alone for $rule._tag harmony', ({ rule, hues }) => {
        const { swatches } = Palette.fromHarmony(Color.of(spaces.OKLCH, [0.6, 0.05, 60]), rule);
        assert.deepStrictEqual(
            deviations(
                swatches.flatMap(({ value }) => Palette.Swatch.fields.value.match(value, { Color: ({ color }) => color.coords, Cmyk: Array.empty<number>, Gray: Array.empty<number> })),
                hues.flatMap((hue) => [0.6, 0.05, hue]),
                1e-4,
            ),
            [],
        );
    });
});
