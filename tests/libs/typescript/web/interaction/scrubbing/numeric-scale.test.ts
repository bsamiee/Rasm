import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Array, Number, Option, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const opacity = NumericScale.make({ minimum: 0, maximum: 1, step: 0.1 });

const offset = NumericScale.make({ step: 5 });

const coarse = NumericScale.make({ minimum: 0, maximum: 10, step: 5 });

const fine = NumericScale.make({ minimum: 0, maximum: 1e-6, step: 1e-7 });

const zoom = NumericScale.make({ minimum: 0.25, maximum: 4, detents: { values: [1, 2], tolerance: 0.05 } });

// --- [TESTS] ---------------------------------------------------------------------------

describe('step', () => {
    it.each([
        { value: 0.2, steps: 1, next: 0.3 },
        { value: 0.7, steps: 1, next: 0.8 },
        { value: 0.25, steps: 1, next: 0.3 },
        { value: 0.25, steps: -1, next: 0.2 },
        { value: 0.95, steps: 10, next: 1 },
        { value: 0.5, steps: 0.1, next: 0.51 },
        { value: 0.51, steps: 0.1, next: 0.52 },
    ])('of $steps from $value reaches $next', ({ value, steps, next }) => {
        assert.strictEqual(opacity.advance(value, steps), next);
    });

    it.each([
        { value: 1.2e-10, direction: 1, stop: 1e-10 },
        { value: 1.5e-10, direction: 1, stop: 2e-10 },
        { value: 1.5e-10, direction: -1, stop: 1e-10 },
        { value: 1.8e-10, direction: -1, stop: 2e-10 },
    ])('of a tenth of a billionth rests from $value towards $direction at $stop', ({ value, direction, stop }) => {
        assert.strictEqual(NumericScale.make({ minimum: 0, maximum: 1e-9, step: 1e-10 }).nearestTick(value, direction), stop);
    });

    it('keeps digits as small as its step', () => {
        assert.strictEqual(fine.advance(2e-7, 1), 3e-7);
    });

    it('runs below zero on a scale with no limits', () => {
        assert.strictEqual(offset.advance(3, -2), -5);
    });
});

describe('drag', () => {
    it.each([
        { from: 2, steps: 0.05, next: 2 },
        { from: 2, steps: 0.1, next: 5 },
        { from: 2, steps: -0.2, next: 0 },
        { from: 5, steps: 0.5, next: 10 },
        { from: 5, steps: -0.5, next: 0 },
        { from: 5, steps: 9, next: 10 },
    ])('of $steps from $from rests at $next', ({ from, steps, next }) => {
        assert.strictEqual(coarse.drag(from, steps), next);
    });
});

it.each([
    { value: 100, direction: 1, moves: false },
    { value: 0, direction: 1, moves: true },
    { value: 0, direction: -1, moves: false },
])('from $value towards $direction moves: $moves', ({ value, direction, moves }) => {
    assert.strictEqual(NumericScale.make({ minimum: 0, maximum: 100, step: 1 }).canMove(value, direction), moves);
});

it('lists its stops, the last one at its limit, or none past the number asked for', () => {
    assert.deepStrictEqual(NumericScale.make({ minimum: 0, maximum: 1, step: 0.3 }).ticks(9), [0, 0.3, 0.6, 0.9, 1]);
    assert.deepStrictEqual(coarse.ticks(3), [0, 5, 10]);
    assert.deepStrictEqual(coarse.ticks(2), []);
    assert.deepStrictEqual(offset.ticks(9), []);
});

describe('detent', () => {
    it.each([
        { value: 0.96, held: 1 },
        { value: 0.94, held: 0.94 },
        { value: 2.04, held: 2 },
    ])('holds $value at $held', ({ value, held }) => {
        assert.strictEqual(zoom.snap(value), held);
    });
});

it('places a value between both limits, and nowhere on an open scale', () => {
    assertSome(opacity.fraction(0.3), 0.3);
    assertSome(opacity.valueAt(0.34), 0.3);
    assertNone(offset.fraction(10));
});

describe('part of a scale', () => {
    const Hundredths = Schema.Int.check(Schema.isBetween({ minimum: -900, maximum: 900 }));

    it.prop(
        'rests and steps where a plain list of the stops inside it does, or is none under two of them',
        { from: Hundredths, step: Schema.Literals([5, 10, 25, 300]), count: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 12 })), limits: Schema.Tuple([Hundredths, Hundredths]), place: Hundredths, presses: Schema.Array(Schema.Literals([-3, -1, 1, 2])).check(Schema.isMaxLength(6)) },
        ({ from, step, count, limits, place, presses }) => {
            const stops = Array.makeBy(count, (at) => from + at * step);
            const minimum = Array.min(limits, Number.Order);
            const maximum = Array.max(limits, Number.Order);
            const inside = stops.filter(Number.between({ minimum, maximum }));
            const whole = NumericScale.make({ minimum: from / 100, maximum: (from + (count - 1) * step) / 100, step: step / 100 });
            const part = whole.restrict({ minimum: minimum / 100, maximum: maximum / 100 });
            const nearest = Array.reduce(inside, 0, (best, stop, at) => (Math.abs(stop - place) <= Math.abs((inside[best] ?? 0) - place) ? at : best));
            const walked = Array.scan(presses, nearest, (at, by) => Number.clamp(at + by, { minimum: 0, maximum: inside.length - 1 }));
            const steps = Option.map(part, (scale) => Array.scan(presses, scale.nearestTick(place / 100), (value, by) => scale.advance(value, by)));
            assert.deepStrictEqual(steps, inside.length < 2 ? Option.none() : Option.some(Array.map(walked, (at) => Array.getUnsafe(inside, at) / 100)));
        },
        { arbitrary: { seed: 42 } },
    );

    it('moves a thumb as far per key as the whole scale does', () => {
        const free = NumericScale.make({ minimum: 0, maximum: 200 });
        assert.strictEqual(Option.getOrThrow(free.restrict({ minimum: 50, maximum: 100 })).advance(60, 1), free.advance(60, 1));
    });
});

it('goes a stride by key and rests on every step', () => {
    const seconds = NumericScale.make({ minimum: 0, maximum: 60, step: 1, stride: 5 });
    assert.deepStrictEqual([seconds.advance(7, 1), seconds.advance(7, -2), seconds.nearestTick(7.4)], [12, 0, 7]);
});

it.each([
    { scale: NumericScale.make({ minimum: 0, maximum: 1, step: 1 / 3 }), value: 1 / 3, options: { maximumFractionDigits: 2 }, text: '0.33' },
    { scale: opacity, value: 0.3, options: { maximumFractionDigits: 0 }, text: '0.3' },
    { scale: NumericScale.make({ minimum: 0, maximum: 1, step: 0.005 }), value: 0.335, options: { style: 'percent' }, text: '33.5%' },
    { scale: NumericScale.make({ minimum: 0, maximum: 5000, step: 5 }), value: 1005, options: { notation: 'compact' }, text: '1.005K' },
    { scale: offset, value: 1500, options: { style: 'unit', unit: 'millimeter' }, text: '1,500 mm' },
] as const)('writes $value as $text, told from the stops beside it', ({ scale, value, options, text }) => {
    assert.strictEqual(
        scale.text(value, (number, more) => new Intl.NumberFormat('en', { ...options, ...more }).format(number)),
        text,
    );
});

it.each([
    { fields: { minimum: 4, maximum: 4 }, refusal: 'minimum below maximum' },
    { fields: { minimum: 0 }, refusal: 'step or stride on a scale open at one end' },
    { fields: { minimum: 0, maximum: 1, detents: { values: [2], tolerance: 0.1 } }, refusal: 'detents between minimum and maximum' },
    { fields: { step: 5, stride: 2 }, refusal: 'stride no shorter than step' },
])('refuses $fields, naming what is missing', ({ fields, refusal }) => {
    assert.throws(() => {
        Schema.decodeSync(NumericScale)(fields);
    }, refusal);
});
