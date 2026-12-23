import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Scale } from '@rasm/color/theme/scale';
import { spaces } from 'colorjs.io/fn';
import { Option } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const WHITE = Color.of(spaces.sRGB, [1, 1, 1]);
const TARGETS = [{ WCAG21: 3 }, { WCAG21: 4.5 }, { WCAG21: 7 }] as const;
const SEED = Color.of(spaces.OKLCH, [0.6, 0.16, 250]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Scale, () => {
    it('stops where its seed first meets each contrast, turning hue with lightness', () => {
        const { stops } = Scale.solve(SEED, { backdrops: [WHITE], targets: TARGETS, shift: 10 });
        assert.deepStrictEqual(
            deviations(
                stops.map((stop) => stop.contrast(WHITE)),
                TARGETS.map(({ WCAG21 }) => WCAG21),
                1e-2,
            ),
            [],
        );
        assert.deepStrictEqual(
            deviations(
                stops.map(({ coords: [lightness, , hue] }) => Option.getOrThrow(Option.fromNullOr(hue)) - 10 * (Option.getOrThrow(Option.fromNullOr(lightness)) - 0.6)),
                TARGETS.map(() => 250),
                1e-6,
            ),
            [],
        );
        assert.deepStrictEqual(
            stops.filter((stop) => !stop.inGamut(spaces.sRGB)),
            [],
        );
    });

    it('finds no stop for a contrast past its last', () => {
        assert.deepStrictEqual(Scale.solve(SEED, { backdrops: [WHITE], targets: TARGETS }).at({ WCAG21: 8 }), Option.none());
    });

    it('keeps a gray seed gray', () => {
        const { stops } = Scale.solve(Color.of(spaces.OKLCH, [0.5, 0, null]), { backdrops: [WHITE], targets: TARGETS });
        assert.deepStrictEqual(
            stops.map(({ coords: [, chroma] }) => chroma),
            [0, 0, 0],
        );
    });
});
