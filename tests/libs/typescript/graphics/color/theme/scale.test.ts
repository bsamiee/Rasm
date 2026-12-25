import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorScale } from '@rasm/color/theme/scale';
import { ViewingConditions } from '@rasm/color/vision/viewing-conditions';
import { spaces } from 'colorjs.io/fn';
import { Option, Result } from 'effect';
import { deviations } from '#/deviations';

// --- [FIXTURES] ------------------------------------------------------------------------

const TARGETS = [{ WCAG21: 3 }, { WCAG21: 4.5 }, { WCAG21: 7 }] as const;
const SEED = Color.of(spaces.OKLCH, [0.6, 0.16, 250]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(ColorScale, () => {
    it('stops where its seed first meets each contrast, turning hue with lightness', () => {
        const { stops } = ColorScale.solve(SEED, { backdrops: [Color.white], targets: TARGETS, shift: 10 }).pipe(Result.getOrThrow);
        assert.deepStrictEqual(
            deviations(
                stops.map((stop) => stop.contrast(Color.white)),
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
        assert.deepStrictEqual(
            ColorScale.solve(SEED, { backdrops: [Color.white], targets: TARGETS })
                .pipe(Result.getOrThrow)
                .findStop({ WCAG21: 8 }),
            Option.none(),
        );
    });

    it('finds each of its stops again by the contrast it was solved for, through the glare of its viewer', () => {
        const scale = ColorScale.solve(SEED, { backdrops: [Color.white], targets: TARGETS, viewing: ViewingConditions.make({ ...ViewingConditions.srgb, glare: 0.1 }) }).pipe(Result.getOrThrow);
        assert.deepStrictEqual(
            TARGETS.map((requirement) => scale.findStop(requirement)),
            scale.stops.map(Option.some),
        );
    });

    it('refuses a contrast no tone reaches, with the tone that comes closest', () => {
        const { reason, closest } = ColorScale.solve(SEED, { backdrops: [Color.white], targets: [{ WCAG21: 22 }] }).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([reason._tag, closest?.toHex()], ['Unsolved', '#000000']);
    });

    it('keeps a gray seed gray', () => {
        const { stops } = ColorScale.solve(Color.of(spaces.OKLCH, [0.5, 0, null]), { backdrops: [Color.white], targets: TARGETS }).pipe(Result.getOrThrow);
        assert.deepStrictEqual(
            stops.map(({ coords: [, chroma] }) => chroma),
            [0, 0, 0],
        );
    });
});
