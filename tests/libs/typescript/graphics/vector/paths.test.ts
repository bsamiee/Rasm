import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Option, Result, Schema } from 'effect';
import { applyToPoint, compose, scale, shear, translate } from 'transformation-matrix';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/vector paths and transforms', () => {
    it('parses SVG arcs, shorthands, and commands, rejects invalid data, and samples curves analytically', () => {
        const circle = Schema.decodeSync(Path.Svg)('M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z');
        const circleMeasure = PathMeasure.of(circle);
        assert.closeTo(Region.of(circle).area(), Math.PI * 100, 0.2, 'circle area');
        assert.closeTo(circleMeasure.length, 20 * Math.PI, 0.05, 'circle circumference');
        assert.isTrue(Result.isFailure(Schema.decodeResult(Path.Svg)('not a path')));

        const half = Option.getOrThrow(circleMeasure.at(circleMeasure.length / 2));
        const tangent = Option.getOrThrow(half.tangent);
        assert.closeTo(half.point.x, -10, 1e-4);
        assert.closeTo(half.point.y, 0, 1e-4);
        assert.closeTo(tangent.x, 0, 1e-3);
        assert.closeTo(tangent.y, -1, 1e-3);
        assert.closeTo(Math.abs(Option.getOrThrow(half.curvature)), 0.1, 0.01);

        const shorthand = Schema.decodeSync(Path.Svg)('M 0 0 h 10 v 5 q 5 0 5 5 t 5 5 c 0 5 5 5 5 0 s 5 -5 5 0');
        const shorthandMeasure = PathMeasure.of(shorthand);
        const shorthandEnd = Option.getOrThrow(shorthandMeasure.at(shorthandMeasure.length));
        assert.strictEqual(shorthand.contours[0]?.segments.length, 6);
        assert.closeTo(shorthandEnd.point.x, 30, 1e-6);
        assert.closeTo(shorthandEnd.point.y, 15, 1e-6);

        const built = Path.fromCommands([
            Path.Command.Move({ to: Point.of(0, 0) }),
            Path.Command.Line({ to: Point.of(10, 0) }),
            Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }),
            Path.Command.Quad({ control: Point.of(5, 15), to: Point.of(0, 10) }),
            Path.Command.Close(),
        ]);
        const roundTripped = Schema.decodeSync(Path.Svg)(built.toSvg());
        assert.deepStrictEqual([roundTripped.contours[0]?.segments.length, roundTripped.contours[0]?.closed], [3, true]);
        assert.closeTo(PathMeasure.of(roundTripped).length, PathMeasure.of(built).length, 1e-6);
        assert.closeTo(Region.of(roundTripped).area(), Region.of(built).area(), 1e-6);
    });

    it('applies affine and SVG viewport transforms and rejects singular/empty domains', () => {
        const affine = Transform.make(compose(translate(3, -4), shear(0.5, -0.25), scale(2, 3)));
        const transformed = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 6 }).transform(affine);
        assert.closeTo(Region.of(transformed).area(), 405, 1e-9);
        const start = transformed.contours[0]?.start;
        assert.isDefined(start);
        assert.closeTo(start.x, 3, 1e-9);
        assert.closeTo(start.y, -4, 1e-9);
        assert.closeTo(Option.getOrThrow(PathMeasure.of(transformed).closest(Point.of(32, 9))).distance, 0, 1e-9);

        assert.isTrue(Result.isFailure(Schema.decodeResult(Box.ViewBox)('1 2 3')));
        assert.isTrue(Option.isNone(Transform.make(scale(0, 1)).inverse()));

        const viewBox = Schema.decodeSync(Box.ViewBox)('0 0 100 50');
        const target = Box.make({ x: 10, y: 20, width: 200, height: 200 });
        assert.isTrue(Option.isNone(Transform.viewport(Box.zero, target)));

        const meetMax = applyToPoint(Option.getOrThrow(Transform.viewport(viewBox, target, Schema.decodeSync(Transform.PreserveAspectRatio)('xMinYMin meet'))), Point.of(100, 50));
        const sliceOrigin = applyToPoint(Option.getOrThrow(Transform.viewport(viewBox, target, Schema.decodeSync(Transform.PreserveAspectRatio)(' defer xMaxYMax slice '))), Point.of(0, 0));
        const stretchedMax = applyToPoint(Option.getOrThrow(Transform.viewport(viewBox, target, Transform.Alignment.cases.None.make({}))), Point.of(100, 50));
        assert.closeTo(meetMax.x, 210, 1e-9);
        assert.closeTo(meetMax.y, 120, 1e-9);
        assert.closeTo(sliceOrigin.x, -190, 1e-9);
        assert.closeTo(sliceOrigin.y, 20, 1e-9);
        assert.closeTo(stretchedMax.x, 210, 1e-9);
        assert.closeTo(stretchedMax.y, 220, 1e-9);
    });
});
