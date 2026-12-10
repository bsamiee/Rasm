import { assert, describe, it } from '@effect/vitest';
import { VectorError } from '@rasm/vector/errors';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Array, ErrorReporter, Option, Result, Schema } from 'effect';
import { applyToPoint, compose, scale, shear, translate } from 'transformation-matrix';

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector paths and transforms', () => {
    it('parses a full circle with binary32 arc precision and correct tangent and curvature', () => {
        const circle = Schema.decodeSync(Path.Svg)('M 10 0 A 10 10 0 0 1 0 10 A 10 10 0 0 1 -10 0 A 10 10 0 0 1 0 -10 A 10 10 0 0 1 10 0 Z');
        const circleMeasure = PathMeasure.of(circle);
        assert.closeTo(Region.of(circle).area(), Math.PI * 100, 1e-4, 'circle area within binary32 arc precision');
        assert.closeTo(circleMeasure.length, 20 * Math.PI, 1e-4, 'circle circumference within binary32 arc precision');

        const half = Option.getOrThrow(circleMeasure.at(circleMeasure.length / 2));
        const tangent = Option.getOrThrow(half.tangent);
        assert.closeTo(half.point.x, -10, 1e-6);
        assert.closeTo(half.point.y, 0, 1e-6);
        assert.closeTo(tangent.x, 0, 1e-5);
        assert.closeTo(tangent.y, -1, 1e-5);
        assert.closeTo(Math.abs(Option.getOrThrow(half.curvature)), 0.1, 1e-4);
    });

    it('refuses invalid SVG path data', () => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Path.Svg)('not a path')));
    });

    it('expands relative shorthands and reflects preceding curve controls', () => {
        const shorthand = Schema.decodeSync(Path.Svg)('M 0 0 h 10 v 5 q 5 0 5 5 t 5 5 c 0 5 5 5 5 0 s 5 -5 5 0');
        assert.deepStrictEqual(shorthand.contours, [
            {
                start: Point.zero,
                segments: [
                    Path.Command.Line({ to: Point.of(10, 0) }),
                    Path.Command.Line({ to: Point.of(10, 5) }),
                    Path.Command.Quad({ control: Point.of(15, 5), to: Point.of(15, 10) }),
                    Path.Command.Quad({ control: Point.of(15, 15), to: Point.of(20, 15) }),
                    Path.Command.Cubic({ control1: Point.of(20, 20), control2: Point.of(25, 20), to: Point.of(25, 15) }),
                    Path.Command.Cubic({ control1: Point.of(25, 10), control2: Point.of(30, 10), to: Point.of(30, 15) }),
                ],
                closed: false,
            },
        ]);
    });

    it('treats a zero-radius SVG arc as a line and an arc to its own endpoint as empty', () => {
        const flatArc = Path.fromCommands([Path.Command.Move({ to: Point.of(0, 0) }), Path.Command.Arc({ rx: 0, ry: 5, rotation: 0, largeArc: false, sweep: true, to: Point.of(10, 0) }), Path.Command.Arc({ rx: 5, ry: 5, rotation: 0, largeArc: false, sweep: true, to: Point.of(10, 0) })]);
        assert.deepStrictEqual(flatArc.contours, [{ start: Point.zero, segments: [Path.Command.Line({ to: Point.of(10, 0) })], closed: false }]);
    });

    it('preserves line and Bézier geometry across an SVG round trip', () => {
        const built = Path.fromCommands([
            Path.Command.Move({ to: Point.of(0, 0) }),
            Path.Command.Line({ to: Point.of(10, 0) }),
            Path.Command.Cubic({ control1: Point.of(15, 0), control2: Point.of(15, 10), to: Point.of(10, 10) }),
            Path.Command.Quad({ control: Point.of(5, 15), to: Point.of(0, 10) }),
            Path.Command.Close(),
        ]);
        const roundTripped = Schema.decodeSync(Path.Svg)(built.toSvg());
        assert.deepStrictEqual(roundTripped.contours, built.contours);
    });

    it('maps affine coordinates in composition order and scales area by the determinant', () => {
        const affine = Transform.make(compose(translate(3, -4), shear(0.5, -0.25), scale(2, 3)));
        const rect = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 6 });
        const transformed = rect.transform(affine);
        assert.closeTo(Region.of(transformed).area(), 405, 1e-9);
        const { start } = Option.getOrThrow(Array.head(transformed.contours));
        assert.closeTo(start.x, 3, 1e-9);
        assert.closeTo(start.y, -4, 1e-9);
        const mappedCorner = Point.of(32, 9);
        assert.closeTo(Option.getOrThrow(PathMeasure.of(transformed).closest(mappedCorner)).distance, 0, 1e-9);

        assert.isTrue(Option.isNone(Transform.make(scale(0, 1)).inverse()));
    });

    it('refuses an empty viewport domain', () => {
        const target = Box.make({ x: 10, y: 20, width: 200, height: 200 });
        assert.isTrue(Option.isNone(Transform.viewport(Box.zero, target)));
    });

    it('uses meet, slice and nonuniform stretch viewport mappings', () => {
        const viewBox = Schema.decodeSync(Box.ViewBox)('0 0 100 50');
        const target = Box.make({ x: 10, y: 20, width: 200, height: 200 });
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

    it('reports corrupt vector inputs as warnings and refusals as ignorable information', () => {
        assert.strictEqual(VectorError.of({ _tag: 'Corrupt' }, 'buf')[ErrorReporter.severity], 'Warn');
        assert.isFalse(VectorError.of({ _tag: 'Corrupt' }, 'buf')[ErrorReporter.ignore]);
        assert.strictEqual(VectorError.of({ _tag: 'Refused' }, 'op')[ErrorReporter.severity], 'Info');
        assert.isTrue(VectorError.of({ _tag: 'Refused' }, 'op')[ErrorReporter.ignore]);
    });
});
