import { assert, it } from '@effect/vitest';
import { RubberBand } from '@rasm/web-motion/rubber-band';

// --- [FIXTURES] ------------------------------------------------------------------------

const band = RubberBand.make({ resistance: 0.55 });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { pull: 'a short pull', overscroll: 100, offset: 55 / 1.055 },
    { pull: 'a pull back', overscroll: -100, offset: -55 / 1.055 },
    { pull: 'a pull far past the view', overscroll: 1e9, offset: 999.998 },
])('gives less than $pull, and never the whole view', ({ overscroll, offset }) => {
    assert.approximately(band.offset(overscroll, 1000), offset, 1e-3);
    assert.isBelow(Math.abs(band.offset(overscroll, 1000)), 1000);
});

it('finds the pull behind a place on screen', () => {
    [-400, -3, 0, 50, 900].forEach((overscroll) => {
        assert.approximately(band.overscroll(band.offset(overscroll, 300), 300), overscroll, 1e-6);
    });
});

it.each([
    { place: 'inside its limits', proposed: 80, value: 80, derivative: 1 },
    { place: 'at a limit', proposed: 100, value: 100, derivative: 1 },
    { place: 'past a limit', proposed: 200, value: 100 + 55 / 1.055, derivative: 0.55 / 1.055 ** 2 },
])('shows $place, and the share of the hand’s speed left there', ({ proposed, value, derivative }) => {
    const shown = band.within(proposed, { minimum: 0, maximum: 100 }, 1000);

    assert.approximately(shown.value, value, 1e-9);
    assert.approximately(shown.derivative, derivative, 1e-9);
});

it('stops dead in a view without room', () => {
    assert.deepStrictEqual(band.within(50, { maximum: 10 }, 0), { value: 10, derivative: 0 });
});
