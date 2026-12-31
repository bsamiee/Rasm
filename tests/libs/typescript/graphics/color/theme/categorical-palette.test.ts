import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { categoricalPalette } from '@rasm/color/theme/categorical-palette';
import { Deficiency } from '@rasm/color/vision/deficiency';
import { spaces } from 'colorjs.io/fn';
import { Array, Number, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nearest = (colors: readonly Color[], span: number) => Number.ReducerMin.combineAll(colors.flatMap((color, index) => colors.slice(Number.max(index - span, 0), index).map((other) => color.deltaE(other, 'OK'))));

// --- [FIXTURES] ------------------------------------------------------------------------

const DICHROMACIES = Array.map(['L', 'M'] as const, (cone) => Deficiency.cases.Anomaly.make({ cone, severity: 1 }));
const SURFACES = Record.map({ light: 0.95, dark: 0.06 }, (gray) => ({ backdrops: Array.of(Color.of(spaces.sRGB, [gray, gray, gray])) }));

// --- [TESTS] ---------------------------------------------------------------------------

describe(categoricalPalette, () => {
    it.prop(
        'keeps eight series apart beside each other, the first three in any order, and no two alike, on every surface and without red or green cones',
        { hue: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 360 })), surface: Schema.Literals(['light', 'dark']) },
        ({ hue, surface }) => {
            const colors = categoricalPalette(Color.of(spaces.OKLCH, [0.6, 0.18, hue]), SURFACES).map((slot) => slot[surface]);
            assert.lengthOf(colors, 8);
            assert.isAtLeast(Number.ReducerMin.combineAll(colors.map((color) => color.contrast(Array.headNonEmpty(SURFACES[surface].backdrops)))), 3);
            assert.isAtLeast(Number.min(nearest(colors, 1), nearest(colors.slice(0, 3), 2)), 0.15);
            DICHROMACIES.forEach((deficiency) => {
                const simulated = colors.map((color) => Deficiency.simulate(deficiency, color));
                assert.isAtLeast(Number.min(nearest(simulated, 1), nearest(simulated.slice(0, 3), 2)), 0.08);
                assert.isAtLeast(nearest(simulated, simulated.length), Color.jnd);
            });
        },
        { arbitrary: { runs: 20, seed: 7 } },
    );

    it('steps a seed without a hue through lightness', () => {
        const slots = categoricalPalette(Color.of(spaces.OKLCH, [0.6, 0, null]), SURFACES);
        assert.isAbove(slots.length, 1);
        assert.isAtLeast(
            nearest(
                slots.map(({ light }) => light),
                1,
            ),
            0.15,
        );
    });
});
