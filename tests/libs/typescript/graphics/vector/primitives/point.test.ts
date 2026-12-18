import { assert, describe, it } from '@effect/vitest';
import { Point } from '@rasm/vector/primitives/point';
import { Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Coordinate = Schema.Finite.check(Schema.isBetween({ minimum: -100, maximum: 100 }));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Point, () => {
    it.each([
        { size: 'whose square overflows', vector: Point.of(1e308, 1e308), unit: Point.of(Math.SQRT1_2, Math.SQRT1_2) },
        { size: 'below the smallest normal number', vector: Point.of(1e-320, 0), unit: Point.of(1, 0) },
    ])('normalizes a vector $size', ({ vector, unit }) => {
        assert.closeTo(Point.distance(Option.getOrThrow(Point.normalize(vector)), unit), 0, 1e-12);
    });

    it('gives the zero vector no direction', () => {
        assert.deepStrictEqual(Point.normalize(Point.zero), Option.none());
    });

    it.each([
        { pair: 'one direction', from: Point.of(1, 0), to: Point.of(5, 0), angle: 0 },
        { pair: 'a right angle', from: Point.of(1, 0), to: Point.of(0, 3), angle: Math.PI / 2 },
        { pair: 'opposite directions', from: Point.of(1, 0), to: Point.of(-2, 0), angle: Math.PI },
        { pair: 'no direction', from: Point.of(1, 0), to: Point.zero, angle: 0 },
        { pair: 'a right angle whose product overflows', from: Point.of(1e308, 1e308), to: Point.of(-1e308, 1e308), angle: Math.PI / 2 },
        { pair: 'a right angle whose product underflows', from: Point.of(1e-320, 1e-320), to: Point.of(-1e-320, 1e-320), angle: Math.PI / 2 },
    ])('measures $pair as $angle radians', ({ from, to, angle }) => {
        assert.closeTo(Point.angle(from, to), angle, 1e-12);
    });

    it.prop(
        'turns a vector a quarter from x toward y at its own length',
        { x: Coordinate, y: Coordinate },
        ({ x, y }) => {
            const turned = Point.perpendicular(Point.of(x, y));
            assert.closeTo(Point.dot(Point.of(x, y), turned), 0, 1e-9);
            assert.closeTo(Point.cross(Point.of(x, y), turned), x ** 2 + y ** 2, 1e-9);
        },
        { arbitrary: { seed: 42 } },
    );
});
