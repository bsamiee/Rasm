import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { GradientStops } from '@rasm/color/gradient-stops';
import { Array, Schema, Struct } from 'effect';
import { deviations } from '#/deviations';

// --- [TYPES] ---------------------------------------------------------------------------

const Stops = Schema.NonEmptyArray(Schema.Struct({ color: Schema.Tuple([Color.UnitInterval, Color.UnitInterval, Color.UnitInterval]), position: Color.UnitInterval })).check(Schema.isMaxLength(6));

// --- [FIXTURES] ------------------------------------------------------------------------

const gradientOf = (stops: typeof Stops.Type) => GradientStops.make({ stops: Array.map(stops, ({ color, position }) => ({ color: Color.of(Color.gamuts.sRGB.space, color), position })) });

// --- [TESTS] ---------------------------------------------------------------------------

describe(GradientStops, () => {
    it.prop('looks the same after a stop is added anywhere', { stops: Stops, inserted: Color.UnitInterval, sampled: Color.UnitInterval }, ({ stops, inserted, sampled }) => {
        const gradient = gradientOf(stops);
        assert.isBelow(gradient.insert(inserted).colorAt(sampled).deltaE(gradient.colorAt(sampled), 'OK'), 1e-4);
    });

    it.prop('gives each stop its own color where no other stands', { stops: Stops }, ({ stops }) => {
        const gradient = gradientOf(stops);
        const uniqueStops = gradient.stops.filter(({ position }) => gradient.stops.filter((other) => other.position === position).length === 1);
        assert.isTrue(uniqueStops.every(({ color, position }) => gradient.colorAt(position).deltaE(color, 'OK') < 1e-6));
    });

    it.prop('spaces stops evenly in the order they stand in', { stops: Stops }, ({ stops }) => {
        const { stops: distributed } = gradientOf(stops).distribute();
        const positions = distributed.map(Struct.get('position'));
        const gaps = Array.window(positions, 2).map(([start, end]) => end - start);
        assert.strictEqual(positions[0], 0);
        assert.deepStrictEqual(
            deviations(
                gaps,
                gaps.map(() => 1 / gaps.length),
                1e-12,
            ),
            [],
        );
        assert.deepStrictEqual(
            distributed.map(({ color }) => color),
            gradientOf(stops)
                .toSorted()
                .stops.map(({ color }) => color),
        );
    });

    it('writes its interpolation in the words of CSS', () => {
        const css = GradientStops.make({
            stops: [
                { color: Color.white, position: 1 },
                { color: Color.black, position: 0 },
            ],
            interpolation: { space: Color.gamuts.sRGB.space },
        }).toCss();
        assert.match(css, /^linear-gradient\(to right in srgb, .+ 0%, .+ 100%\)$/v);
    });
});
