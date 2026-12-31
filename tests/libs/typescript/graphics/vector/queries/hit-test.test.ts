import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { HitTest } from '@rasm/vector/queries/hit-test';
import { Number, Option, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -50, maximum: 50 }));
const Radius = Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { Fill, Stroke, Disk } = HitTest.Mark.cases;

const DRAWN = {
    frame: Fill.make({ path: Path.concat(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 40, height: 40 }), Path.fromShape({ _tag: 'Rect', x: 10, y: 10, width: 20, height: 20 })), fillRule: 'evenodd' }),
    nothing: Fill.make({ path: Path.empty }),
    rule: Stroke.make({ path: Path.fromShape({ _tag: 'Line', x1: 0, y1: 5, x2: 80, y2: 5 }), width: 4 }),
    dot: Disk.make({ center: Point.of(5, 5), radius: 3 }),
};

const MARKS = HitTest.of(Struct.keys(DRAWN), (name) => DRAWN[name]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(HitTest, () => {
    it.each([
        { place: 'where three overlap, the last drawn first', target: Point.of(5, 5), tolerance: 0, items: ['dot', 'rule', 'frame'] },
        { place: 'inside a hole of a fill', target: Point.of(20, 20), tolerance: 0, items: [] },
        { place: 'at the edge of a stroke', target: Point.of(60, 7), tolerance: 0, items: ['rule'] },
        { place: 'past the edge of a stroke', target: Point.of(60, 7.5), tolerance: 0, items: [] },
        { place: 'within tolerance of a stroke', target: Point.of(60, 7.5), tolerance: 0.5, items: ['rule'] },
    ])('meets the marks $place', ({ target, tolerance, items }) => {
        assert.deepStrictEqual(
            MARKS.at(target, tolerance).map(({ item }) => item),
            items,
        );
    });

    it('points to where the nearest mark is drawn, up to a distance', () => {
        const target = Point.of(20, 26);
        assert.deepStrictEqual(MARKS.nearest(target), Option.some({ item: 'frame', point: Point.of(20, 30), distance: 4 }));
        assert.deepStrictEqual([MARKS.nearest(target, 4), MARKS.nearest(target, 3.9)].map(Option.isSome), [true, false]);
    });

    it('takes the last drawn of the marks under a point', () => {
        assert.deepStrictEqual(MARKS.nearest(Point.of(5, 5)), Option.some({ item: 'dot', point: Point.of(5, 5), distance: 0 }));
    });

    it.prop(
        'finds a disk as near as a scan of every disk finds',
        { disks: Schema.Array(Schema.Struct({ x: Coordinate, y: Coordinate, radius: Radius })).check(Schema.isBetweenLength(1, 30)), x: Coordinate, y: Coordinate },
        ({ disks, x, y }) => {
            const reach = (disk: (typeof disks)[number]) => Math.max(0, Math.hypot(disk.x - x, disk.y - y) - disk.radius);
            const { item, distance } = Option.getOrThrow(HitTest.of(disks, (disk) => Disk.make({ center: Point.of(disk.x, disk.y), radius: disk.radius })).nearest(Point.of(x, y)));
            const least = Number.ReducerMin.combineAll(disks.map(reach));
            assert.closeTo(distance, least, 1e-9);
            assert.closeTo(reach(item), least, 1e-9);
        },
        { arbitrary: { seed: 42 } },
    );
});
