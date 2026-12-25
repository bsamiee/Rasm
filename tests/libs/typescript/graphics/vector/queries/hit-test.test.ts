import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { HitTest } from '@rasm/vector/queries/hit-test';
import { Number, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -50, maximum: 50 }));
const Radius = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 }));

// --- [FIXTURES] ------------------------------------------------------------------------

const MARKS = HitTest.of([
    HitTest.Mark.cases.Fill.make({ path: Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 40 }), Path.fromShape({ _tag: 'Rect', x: 10, y: 10, width: 20, height: 20 })), fillRule: 'evenodd' }),
    HitTest.Mark.cases.Fill.make({ path: Path.empty }),
    HitTest.Mark.cases.Stroke.make({ path: Path.fromShape({ _tag: 'Line', x1: 0, y1: 5, x2: 80, y2: 5 }), width: 4 }),
    HitTest.Mark.cases.Disk.make({ center: Point.of(5, 5), radius: 3 }),
]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(HitTest, () => {
    it.each([
        { place: 'where three overlap, the last drawn first', target: Point.of(5, 5), tolerance: 0, marks: [3, 2, 0] },
        { place: 'inside a hole of a fill', target: Point.of(20, 20), tolerance: 0, marks: [] },
        { place: 'at the edge of a stroke', target: Point.of(60, 7), tolerance: 0, marks: [2] },
        { place: 'past the edge of a stroke', target: Point.of(60, 7.5), tolerance: 0, marks: [] },
        { place: 'within tolerance of a stroke', target: Point.of(60, 7.5), tolerance: 0.5, marks: [2] },
    ])('meets the marks $place', ({ target, tolerance, marks }) => {
        assert.deepStrictEqual(
            MARKS.at(target, tolerance).map(({ mark }) => mark),
            marks,
        );
    });

    it('points to where the nearest mark is drawn, up to a distance', () => {
        const target = Point.of(20, 26);
        assert.deepStrictEqual(MARKS.nearest(target), Option.some({ mark: 0, point: Point.of(20, 30), distance: 4 }));
        assert.deepStrictEqual([MARKS.nearest(target, 4), MARKS.nearest(target, 3.9)].map(Option.isSome), [true, false]);
    });

    it('takes the last drawn of the marks under a point', () => {
        assert.deepStrictEqual(MARKS.nearest(Point.of(5, 5)), Option.some({ mark: 3, point: Point.of(5, 5), distance: 0 }));
    });

    it.prop(
        'finds a disk as near as a scan of every disk finds',
        { disks: Schema.Array(Schema.Struct({ x: Coordinate, y: Coordinate, radius: Radius })).check(Schema.isBetweenLength(1, 30)), x: Coordinate, y: Coordinate },
        ({ disks, x, y }) => {
            const reaches = disks.map((disk) => Math.max(0, Math.hypot(disk.x - x, disk.y - y) - disk.radius));
            const { mark, distance } = Option.getOrThrow(HitTest.of(disks.map((disk) => HitTest.Mark.cases.Disk.make({ center: Point.of(disk.x, disk.y), radius: disk.radius }))).nearest(Point.of(x, y)));
            const least = Number.ReducerMin.combineAll(reaches);
            assert.closeTo(distance, least, 1e-9);
            assert.closeTo(reaches[mark] ?? Infinity, least, 1e-9);
        },
        { arbitrary: { seed: 42 } },
    );
});
