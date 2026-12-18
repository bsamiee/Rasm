import { assert, describe, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Quad, () => {
    it('lists the corners of a box in the order they are drawn', () => {
        assert.deepStrictEqual(Quad.fromBox(Box.make({ x: 1, y: 2, width: 10, height: 4 })).corners, [Point.of(1, 2), Point.of(11, 2), Point.of(11, 6), Point.of(1, 6)]);
    });

    it('centers on the mean of its corners, inside the box that bounds them', () => {
        const { center, bounds } = Quad.make({ upperLeft: Point.of(2, 0), upperRight: Point.of(10, 4), lowerLeft: Point.of(-2, 8), lowerRight: Point.of(6, 16) });
        assert.deepStrictEqual(center, Point.of(4, 7));
        assert.deepStrictEqual(bounds, Box.make({ x: -2, y: 0, width: 12, height: 16 }));
    });
});
