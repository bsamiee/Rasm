import { assert, describe, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Option, Result, Schema } from 'effect';
import { compose, rotate, scale, translate } from 'transformation-matrix';

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Finite.check(Schema.isBetween({ minimum: -100, maximum: 100 }));
const Factor = Schema.Finite.check(Schema.isBetween({ minimum: 0.25, maximum: 4 }));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Transform, () => {
    it.prop(
        'scales, rotates, and translates arbitrary points and recovers them from those coordinates',
        { x: Coordinate, y: Coordinate, tx: Coordinate, ty: Coordinate, sx: Factor, sy: Factor, angle: Coordinate },
        ({ x, y, tx, ty, sx, sy, angle }) => {
            const transform = Transform.make(compose(translate(tx, ty), rotate(angle), scale(sx, sy)));
            const point = Point.of(x, y);
            const placed = { x: tx + x * sx * Math.cos(angle) - y * sy * Math.sin(angle), y: ty + x * sx * Math.sin(angle) + y * sy * Math.cos(angle) };
            assert.closeTo(Point.distance(transform.apply(point), placed), 0, 1e-9);
            assert.closeTo(Point.distance(Option.getOrThrow(transform.inverse()).apply(placed), point), 0, 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );

    it('has no inverse once it flattens an axis', () => {
        assert.deepStrictEqual(Transform.make(scale(0, 1)).inverse(), Option.none());
    });

    it('applies an SVG transform list from its last function to its first', () => {
        const moved = Schema.decodeSync(Transform.Svg)('translate(10, 20) rotate(90)').apply(Point.of(5, 0));
        assert.closeTo(Point.distance(moved, Point.of(10, 25)), 0, 1e-9);
    });

    it('bounds the corners of a turned box', () => {
        const { minX, minY, maxX, maxY } = Schema.decodeSync(Transform.Svg)('translate(10, 20) rotate(90)').applyBox(Box.make({ x: 0, y: 0, width: 10, height: 4 }));
        assert.closeTo(minX, 6, 1e-9);
        assert.closeTo(minY, 20, 1e-9);
        assert.closeTo(maxX, 10, 1e-9);
        assert.closeTo(maxY, 30, 1e-9);
    });

    it('refuses a function SVG lacks', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Transform.Svg)('bogus(1)')));
    });

    it.each([
        { attribute: 'xMinYMin meet', origin: Point.of(10, 20), corner: Point.of(210, 120) },
        { attribute: ' defer xMaxYMax slice ', origin: Point.of(-190, 20), corner: Point.of(210, 220) },
        { attribute: 'xMidYMid', origin: Point.of(10, 70), corner: Point.of(210, 170) },
        { attribute: 'none', origin: Point.of(10, 20), corner: Point.of(210, 220) },
    ])('fits a viewBox twice as wide as high into a square by "$attribute"', ({ attribute, origin, corner }) => {
        const placed = Option.getOrThrow(Transform.viewport(Box.make({ x: 0, y: 0, width: 100, height: 50 }), Box.make({ x: 10, y: 20, width: 200, height: 200 }), Schema.decodeSync(Transform.PreserveAspectRatio)(attribute)));
        assert.closeTo(Point.distance(placed.apply(Point.zero), origin), 0, 1e-9);
        assert.closeTo(Point.distance(placed.apply(Point.of(100, 50)), corner), 0, 1e-9);
    });

    it('fits no empty viewBox', () => {
        assert.deepStrictEqual(Transform.viewport(Box.zero, Box.make({ x: 10, y: 20, width: 200, height: 200 })), Option.none());
    });

    it('refuses a fit SVG lacks', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Transform.PreserveAspectRatio)('xMidYMid stretch')));
    });
});
