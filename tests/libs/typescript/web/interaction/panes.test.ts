import { assert, describe, it } from '@effect/vitest';
import { Panes } from '@rasm/web-interaction/panes';
import { Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const panes = [
    { minimum: 20, maximum: 60, collapsedSize: 0 },
    { minimum: 30, maximum: 100 },
    { minimum: 10, maximum: 40, collapsedSize: 4 },
];

const layout = (...sizes: readonly number[]) => Panes.make({ panes, sizes });

// --- [TESTS] ---------------------------------------------------------------------------

describe('separator', () => {
    it.each([
        { separator: 0, delta: 10, next: [40, 35, 25] },
        { separator: 0, delta: 22, next: [52, 30, 18] },
        { separator: 0, delta: -5, next: [25, 50, 25] },
        { separator: 0, delta: -15, next: [20, 55, 25] },
        { separator: 0, delta: -25, next: [0, 75, 25] },
        { separator: 1, delta: -10, next: [30, 35, 35] },
        { separator: 1, delta: -17, next: [30, 30, 40] },
        { separator: 1, delta: 12, next: [30, 57, 13] },
    ])('$separator moved by $delta leaves $next', ({ separator, delta, next }) => {
        assert.deepStrictEqual(layout(30, 45, 25).resize(separator, delta).sizes, next);
    });

    it('takes from the pane beyond once the nearer one is at its smallest', () => {
        assert.deepStrictEqual(layout(50, 35, 15).resize(1, -20).sizes, [35, 30, 35]);
    });
});

describe('key step', () => {
    it.each([
        { by: 'inside its limits', separator: 0, delta: 1, from: [30, 45, 25], next: [31, 44, 25] },
        { by: 'past the largest pane before it', separator: 0, delta: 1, from: [60, 30, 10], next: [60, 30, 10] },
        { by: 'that folds the pane before it', separator: 0, delta: -1, from: [20, 55, 25], next: [0, 75, 25] },
        { by: 'that opens the pane before it', separator: 0, delta: 1, from: [0, 75, 25], next: [20, 55, 25] },
        { by: 'that folds the pane after it', separator: 1, delta: 1, from: [30, 60, 10], next: [30, 66, 4] },
        { by: 'that opens the pane after it', separator: 1, delta: -1, from: [30, 66, 4], next: [30, 60, 10] },
    ])('$by goes from $from to $next', ({ separator, delta, from, next }) => {
        assert.deepStrictEqual(layout(...from).step(separator, delta).sizes, next);
    });
});

it.prop('keeps the whole length and each pane at a size it may have, and tells how far a separator reaches', { separator: Schema.Literals([0, 1]), delta: Schema.Finite.check(Schema.isBetween({ minimum: -120, maximum: 120 })) }, ({ separator, delta }) => {
    const { sizes } = layout(30, 45, 25).resize(separator, delta);
    assert.approximately(Number.sumAll(sizes), 100, 1e-9);
    panes.forEach(({ minimum, maximum, collapsedSize }, at) => assert.isTrue(sizes[at] === collapsedSize || Number.between(sizes[at] ?? 0, { minimum, maximum })));
    assert.isTrue(Number.between(sizes[separator] ?? 0, layout(30, 45, 25).limits(separator)));
});
