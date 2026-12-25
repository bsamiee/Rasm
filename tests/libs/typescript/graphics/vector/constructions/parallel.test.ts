import { assert, describe, it } from '@effect/vitest';
import { parallel } from '@rasm/vector/constructions/parallel';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Number } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const BEND = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10)]], false);

// --- [TESTS] ---------------------------------------------------------------------------

describe(parallel, () => {
    it.each([
        { side: 'inside its bend, toward y', distance: 2, run: [Point.of(0, 2), Point.of(8, 2), Point.of(8, 10)] },
        { side: 'outside its bend, to a miter', distance: -2, run: [Point.of(0, -2), Point.of(12, -2), Point.of(12, 10)] },
    ])('follows an open line $side', ({ distance, run }) => {
        const drawn = parallel(BEND, distance, Path.Join.cases.Miter.make({ limit: 4 })).toPolygons();
        assert.deepStrictEqual(
            drawn.map((points) => points.map(({ x, y }) => Point.of(Number.round(x, 9), Number.round(y, 9)))),
            [run],
        );
    });

    it('turns around a bend by the join it takes', () => {
        const { length } = PathMeasure.of(parallel(BEND, -2, Path.Join.cases.Round.make({})));
        assert.closeTo(length, 10 + 10 + Math.PI, 1e-5);
    });
});
