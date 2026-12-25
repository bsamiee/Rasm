import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { NumericScale } from '@rasm/web-interaction/scrubbing/scale';
import { Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const opacity = NumericScale.make({ minimum: 0, maximum: 1, step: 0.1 });

const offset = NumericScale.make({ step: 5 });

const coarse = NumericScale.make({ minimum: 0, maximum: 10, step: 5 });

const fine = NumericScale.make({ minimum: 0, maximum: 1e-6, step: 1e-7 });

const zoom = NumericScale.make({ minimum: 0.25, maximum: 4, detents: { at: [1, 2], within: 0.05 } });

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
        assert.strictEqual(NumericScale.make({ minimum: 0, maximum: 1e-9, step: 1e-10 }).nearest(value, direction), stop);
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
    assert.deepStrictEqual(NumericScale.make({ minimum: 0, maximum: 1, step: 0.3 }).stops(9), [0, 0.3, 0.6, 0.9, 1]);
    assert.deepStrictEqual(coarse.stops(3), [0, 5, 10]);
    assert.deepStrictEqual(coarse.stops(2), []);
    assert.deepStrictEqual(offset.stops(9), []);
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
    assertSome(opacity.at(0.34), 0.3);
    assertNone(offset.fraction(10));
});

it.each([{ minimum: 4, maximum: 4 }, { minimum: 0 }, { minimum: 0, maximum: 1, step: 0 }, { minimum: 0, maximum: 1, detents: { at: [2], within: 0.1 } }])('refuses %o', (fields) => {
    assert.isTrue(Schema.decodeExit(NumericScale)(fields)._tag === 'Failure');
});
