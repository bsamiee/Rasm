import { Workload } from '@rasm/bench/workload';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Array, identity } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYOUT = FocusStrip.Layout.make({ slots: 7, heroWidth: 224, neighborScale: 0.825, heroGap: 16, outerGap: 8, coupledGap: 4, mode: 'spatial-anchor' });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-ui', () => {
    it('focus strip stepped through a gallery', async ({ bench }) => {
        await Workload.measure(
            bench,
            [10, 1000].map((count) => [count, count] as const),
            (workload) => [
                workload('FocusStrip.window+FocusStrip.place steps', {
                    work: (count) =>
                        Array.makeBy(count, (active) => {
                            const range = FocusStrip.window({ count, active, slots: LAYOUT.slots, mode: LAYOUT.mode });
                            return { range, placed: FocusStrip.place(LAYOUT, { count, active, window: range, coupled: (left, right) => left % 8 === 2 && right === left + 1 }) };
                        }),
                    verify: (steps, count) => {
                        assert.strictEqual(steps.length, count);
                        assert.isTrue(
                            steps.every(
                                ({ range: { beforeCount, start, end, afterCount }, placed: { items } }, active) =>
                                    beforeCount + end - start + afterCount === count &&
                                    items.length === Math.min(LAYOUT.slots, count) &&
                                    items.every((item, slot) => item.index === start + slot && item.active === (item.index === active) && item.scale === (item.active ? 1 : LAYOUT.neighborScale)) &&
                                    items.some((item) => item.active) &&
                                    Array.window(items, 2).every(([left, right]) => left.x < right.x),
                            ),
                        );
                    },
                    digest: (steps) => steps.map(({ placed }) => placed.heroX),
                    cost: identity,
                }),
            ],
        );
    });
});
