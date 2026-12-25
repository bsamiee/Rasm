import { assert, describe, it } from '@effect/vitest';
import { Panes } from '@rasm/web-interaction/panes';
import { Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const layers = Panes.Pane.make({ minimum: 20, maximum: 60, collapsed: 0 });

const canvas = Panes.Pane.make({ minimum: 30, maximum: 100 });

const inspector = Panes.Pane.make({ minimum: 10, maximum: 40 });

const panes = [layers, canvas, inspector];

const sizes = [30, 45, 25];

// --- [TESTS] ---------------------------------------------------------------------------

describe('separator after the first pane', () => {
    it.each([
        { delta: 10, next: [40, 35, 25] },
        { delta: 22, next: [52, 30, 18] },
        { delta: 100, next: [60, 30, 10] },
        { delta: -5, next: [25, 50, 25] },
        { delta: -15, next: [20, 55, 25] },
        { delta: -25, next: [0, 75, 25] },
    ])('moved by $delta leaves $next', ({ delta, next }) => {
        assert.deepStrictEqual(Panes.resize(sizes, panes, 0, delta), next);
    });

    it('takes a key step the pane would swallow the whole way, to collapse and to open', () => {
        assert.deepStrictEqual(Panes.step([20, 55, 25], panes, 0, -1), [0, 75, 25]);
        assert.deepStrictEqual(Panes.step([0, 75, 25], panes, 0, 1), [20, 55, 25]);
        assert.deepStrictEqual(Panes.step([30, 45, 25], panes, 0, 1), [31, 44, 25]);
        assert.deepStrictEqual(Panes.step([60, 30, 10], panes, 0, 1), [60, 30, 10]);
    });

    it('reaches from the collapsed size to what the others can give', () => {
        assert.deepStrictEqual(Panes.limits(sizes, panes, 0), { minimum: 0, maximum: 60 });
    });
});

describe('separator before the last pane', () => {
    it.each([
        { delta: -10, next: [30, 35, 35] },
        { delta: -17, next: [30, 30, 40] },
        { delta: 12, next: [30, 57, 13] },
    ])('moved by $delta leaves $next', ({ delta, next }) => {
        assert.deepStrictEqual(Panes.resize(sizes, panes, 1, delta), next);
    });

    it('takes from the pane beyond once the nearer one is at its smallest', () => {
        assert.deepStrictEqual(Panes.resize([50, 35, 15], panes, 1, -20), [35, 30, 35]);
    });
});

it.prop('keeps the whole length and every pane within its limits', { separator: Schema.Literals([0, 1]), delta: Schema.Int.check(Schema.isBetween({ minimum: -120, maximum: 120 })) }, ({ separator, delta }) => {
    const next = Panes.resize(sizes, panes, separator, delta);
    assert.approximately(Number.sumAll(next), 100, 1e-6);
    next.forEach((size, at) => assert.isTrue(size === panes[at]?.collapsed || Number.between(size, { minimum: panes[at]?.minimum ?? Infinity, maximum: panes[at]?.maximum ?? 0 })));
});
