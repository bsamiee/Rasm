import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { NumericScale } from '@rasm/web-interaction/scrubbing/scale';
import { Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const opacity = NumericScale.make({ minimum: 0, maximum: 1, step: 0.1 });

const offset = NumericScale.make({ step: 5 });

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

    it('runs below zero on a scale with no limits', () => {
        assert.strictEqual(offset.advance(3, -2), -5);
    });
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

it.each([{ minimum: 4, maximum: 4 }, { minimum: 0 }, { minimum: 0, maximum: 1, step: 0 }])('refuses %o', (fields) => {
    assert.isTrue(Schema.decodeExit(NumericScale)(fields)._tag === 'Failure');
});
