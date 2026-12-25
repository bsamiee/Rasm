import { assert, it } from '@effect/vitest';
import { RubberBand } from '@rasm/web-motion/rubber-band';
import { Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const band = RubberBand.make({ resistance: 0.55 });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { pull: 'a short pull', overscroll: 100, value: 55 / 1.055 },
    { pull: 'a pull back', overscroll: -100, value: -55 / 1.055 },
    { pull: 'a pull far past the view', overscroll: 1e9, value: 999.998 },
])('gives less than $pull, and never the whole view', ({ overscroll, value }) => {
    const shown = band.clamp(overscroll, { minimum: 0, maximum: 0 }, 1000);

    assert.approximately(shown.value, value, 1e-3);
    assert.isBelow(Math.abs(shown.value), 1000);
});

it.prop(
    'finds the pull behind any place on screen, on both sides of its limits',
    { pull: Schema.Finite.check(Schema.isBetween({ minimum: -900, maximum: 900 })), minimum: Schema.Finite.check(Schema.isBetween({ minimum: -200, maximum: 0 })), room: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 200 })) },
    ({ pull, minimum, room }) => {
        const limits = { minimum, maximum: minimum + room };

        assert.approximately(band.invert(band.clamp(pull, limits, 300).value, limits, 300), pull, 1e-6);
    },
);

it.each([
    { place: 'inside its limits', proposed: 80, value: 80, derivative: 1 },
    { place: 'at a limit', proposed: 100, value: 100, derivative: 1 },
    { place: 'past a limit', proposed: 200, value: 100 + 55 / 1.055, derivative: 0.55 / 1.055 ** 2 },
])('shows $place, and the share of the hand’s speed left there', ({ proposed, value, derivative }) => {
    const shown = band.clamp(proposed, { minimum: 0, maximum: 100 }, 1000);

    assert.approximately(shown.value, value, 1e-9);
    assert.approximately(shown.derivative, derivative, 1e-9);
});

it('stops dead in a view without room', () => {
    assert.deepStrictEqual([band.clamp(50, { maximum: 10 }, 0), band.invert(50, { maximum: 10 }, 0)], [{ value: 10, derivative: 0 }, 10]);
});
