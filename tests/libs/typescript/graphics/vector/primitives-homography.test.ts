import { assert, describe, it } from '@effect/vitest';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Homography } from '@rasm/vector/primitives/homography';
import { Length } from '@rasm/vector/primitives/length';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Option, Result, Schema } from 'effect';
import { compose, rotate, scale, translate } from 'transformation-matrix';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Coord = Schema.Finite.check(Schema.isBetween({ minimum: -100, maximum: 100 }));
const Extent = Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 50 }));
const NonZeroScale = Schema.Finite.check(Schema.isBetween({ minimum: 0.25, maximum: 4 }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector primitives and homography', () => {
    it('normalizes an overflowing vector to unit magnitude', () => {
        const huge = Option.getOrThrow(Point.normalize(Point.of(1e308, 1e308)));
        assert.closeTo(huge.x, Math.SQRT1_2, 1e-12);
        assert.closeTo(huge.y, Math.SQRT1_2, 1e-12);
    });

    it('normalizes a subnormal vector without losing direction', () => {
        const subnormal = Option.getOrThrow(Point.normalize(Point.of(1e-320, 0)));
        assert.closeTo(subnormal.x, 1, 1e-12);
        assert.closeTo(subnormal.y, 0, 1e-12);
    });

    it('cannot normalize the zero vector', () => {
        assert.isTrue(Option.isNone(Point.normalize(Point.zero)));
    });

    it.each([
        { other: Point.of(5, 0), expected: 0 },
        { other: Point.of(0, 3), expected: Math.PI / 2 },
        { other: Point.of(-2, 0), expected: Math.PI },
        { other: Point.zero, expected: 0 },
    ])('measures the angle to $other as $expected', ({ other, expected }) => {
        assert.closeTo(Point.angle(Point.of(1, 0), other), expected, 1e-12);
    });

    it.each([1e308, 1e-320])('measures the right angle between finite vectors of scale %s', (magnitude) => {
        assert.closeTo(Point.angle(Point.of(magnitude, magnitude), Point.of(-magnitude, magnitude)), Math.PI / 2, 1e-12);
    });

    it.prop(
        'perpendicular preserves magnitude and produces an orthogonal vector',
        { x: Coord, y: Coord },
        ({ x, y }) => {
            const p = Point.of(x, y);
            const perp = Point.perpendicular(p);
            assert.closeTo(Point.dot(p, perp), 0, 1e-9);
            assert.closeTo(Point.distance(Point.zero, p), Point.distance(Point.zero, perp), 1e-9);
        },
        { arbitrary: { seed: 42 } },
    );

    it.prop(
        'the four corners of a box recover its bounds and centroid',
        { x: Coord, y: Coord, w: Extent, h: Extent },
        ({ x, y, w, h }) => {
            const box = Box.make({ x, y, width: w, height: h });
            const quad = Quad.fromBox(box);
            assert.closeTo(quad.center.x, box.center.x, 1e-9);
            assert.closeTo(quad.center.y, box.center.y, 1e-9);
            assert.closeTo(quad.bounds.x, box.x, 1e-12);
            assert.closeTo(quad.bounds.y, box.y, 1e-12);
            assert.closeTo(quad.bounds.width, box.width, 1e-12);
            assert.closeTo(quad.bounds.height, box.height, 1e-12);
            assert.deepStrictEqual(quad.corners, [Point.of(x, y), Point.of(x + w, y), Point.of(x + w, y + h), Point.of(x, y + h)]);
        },
        { arbitrary: { seed: 42 } },
    );

    it('orders reversed bounds and refuses an inset exceeding the available width', () => {
        const inverted = Box.fromBounds({ minX: 10, minY: 20, maxX: 2, maxY: 5 });
        assert.deepStrictEqual([inverted.x, inverted.y, inverted.width, inverted.height], [2, 5, 8, 15]);
        assert.isTrue(Box.make({ x: 0, y: 0, width: 0, height: 10 }).isEmpty);
        assert.isTrue(Option.isNone(inverted.inset(5)));
        assert.deepStrictEqual(Option.getOrThrow(inverted.inset(2, 3)), Box.make({ x: 4, y: 8, width: 4, height: 9 }));
        assert.deepStrictEqual(inverted.pad(1, 2), Box.make({ x: 1, y: 3, width: 10, height: 19 }));
    });

    it('decodes comma-separated, signed and exponential ViewBox components', () => {
        const parsed = Schema.decodeSync(Box.ViewBox)('  -1.5, +2.5 1.E2, 50 ');
        assert.deepStrictEqual(parsed, Box.make({ x: -1.5, y: 2.5, width: 100, height: 50 }));
        assert.strictEqual(Schema.encodeSync(Box.ViewBox)(parsed), '-1.5 2.5 100 50');
        assert.isTrue(Result.isFailure(Schema.decodeResult(Box.ViewBox)('1 2 3')));
        assert.isTrue(Result.isFailure(Schema.decodeResult(Box.ViewBox)('1,,2 3 4')));
    });

    it.each([
        { css: '1in', unit: 'px' as const, expected: 96 },
        { css: '72pt', unit: 'in' as const, expected: 1 },
        { css: '6pc', unit: 'px' as const, expected: 96 },
        { css: '2.54cm', unit: 'in' as const, expected: 1 },
        { css: '25.4mm', unit: 'in' as const, expected: 1 },
        { css: '40Q', unit: 'cm' as const, expected: 1 },
        { css: '12', unit: 'px' as const, expected: 12 },
    ])('converts CSS Length $css to $expected $unit', ({ css, unit, expected }) => {
        const decoded = Schema.decodeSync(Length.Css)(css);
        assert(Length.guards.Absolute(decoded));
        assert.closeTo(Length.to(decoded, unit), expected, 1e-9);
    });

    it('preserves percentages and refuses unsupported relative lengths', () => {
        const pct = Schema.decodeSync(Length.Css)('50%');
        assert.deepStrictEqual(pct, Length.cases.Percentage.make({ value: 50 }));
        assert.strictEqual(Schema.encodeSync(Length.Css)(pct), '50%');
        assert.isTrue(Result.isFailure(Schema.decodeResult(Length.Css)('12em')));
    });

    it('infers the missing height from the ViewBox aspect ratio and absolute width', () => {
        const pct = Length.cases.Percentage.make({ value: 50 });
        const vb = Option.some(Box.make({ x: 0, y: 0, width: 200, height: 100 }));
        const fromOne = Option.getOrThrow(Length.natural({ width: Option.some(Length.cases.Absolute.make({ value: 50, unit: 'px' })), height: Option.none(), viewBox: vb }));
        assert.deepStrictEqual(fromOne, { width: 50, height: 25 });

        const fromViewBoxOnly = Option.getOrThrow(Length.natural({ width: Option.some(pct), height: Option.none(), viewBox: vb }));
        assert.deepStrictEqual(fromViewBoxOnly, { width: 200, height: 100 });

        assert.isTrue(Option.isNone(Length.natural({ width: Option.none(), height: Option.none(), viewBox: Option.some(Box.zero) })));
    });

    it.prop(
        'an affine inverse recovers the original point',
        { tx: Coord, ty: Coord, sx: NonZeroScale, sy: NonZeroScale, angle: Coord },
        ({ tx, ty, sx, sy, angle }) => {
            const m = Transform.make(compose(translate(tx, ty), rotate(angle * 0.01), scale(sx, sy)));
            const inv = Option.getOrThrow(m.inverse());
            const p = Point.of(7, -3);
            const round = inv.apply(m.apply(p));
            assert.closeTo(round.x, p.x, 1e-6);
            assert.closeTo(round.y, p.y, 1e-6);
        },
        { arbitrary: { seed: 42 } },
    );

    it('reflection reverses the winding of a rectangle without changing its signed-area magnitude', () => {
        const reflect = Transform.make(scale(-1, 1));
        const rect = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 4, height: 3 });
        assert.closeTo(rect.transform(reflect).signedArea(), -rect.signedArea(), 1e-9);
    });

    it('composes SVG transforms in SVG order and returns the bounding box of the transformed corners', () => {
        const parsed = Schema.decodeSync(Transform.Svg)('translate(10, 20) rotate(90)');
        const pt = parsed.apply(Point.of(5, 0));
        assert.closeTo(pt.x, 10, 1e-9);
        assert.closeTo(pt.y, 25, 1e-9);
        assert.isTrue(Result.isFailure(Schema.decodeResult(Transform.Svg)('bogus(1)')));

        const rotatedBox = parsed.applyBox(Box.make({ x: 0, y: 0, width: 10, height: 4 }));
        assert.closeTo(rotatedBox.x, 6, 1e-9);
        assert.closeTo(rotatedBox.y, 20, 1e-9);
        assert.closeTo(rotatedBox.width, 4, 1e-9);
        assert.closeTo(rotatedBox.height, 10, 1e-9);
    });

    it('maps a square to a trapezoid and preserves the perspective intersection of its diagonals', () => {
        const unitQuad = Quad.fromBox(Box.make({ x: 0, y: 0, width: 10, height: 10 }));
        const trapezoid = Quad.make({
            upperLeft: Point.of(2, 0),
            upperRight: Point.of(8, 0),
            lowerLeft: Point.of(0, 12),
            lowerRight: Point.of(10, 12),
        });
        const h = Option.getOrThrow(Homography.between(unitQuad, trapezoid));
        const hInv = Option.getOrThrow(h.inverse());

        const mappedQuad = Option.getOrThrow(h.applyQuad(unitQuad));
        Array.zip(mappedQuad.corners, trapezoid.corners).forEach(([actual, expected]) => assert.closeTo(Point.distance(actual, expected), 0, 1e-9));
        const center = Option.getOrThrow(h.apply(Point.of(5, 5)));
        assert.closeTo(center.x, 5, 1e-9);
        assert.closeTo(center.y, 4.5, 1e-9);

        const centerRound = Option.getOrThrow(hInv.apply(center));
        assert.closeTo(centerRound.x, 5, 1e-9);
        assert.closeTo(centerRound.y, 5, 1e-9);

        const diagonal = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 10, y2: 10 });
        const warped = Option.getOrThrow(h.applyPath(diagonal, Path.Tolerance.make(1e-2)));
        const bounds = Option.getOrThrow(warped.bounds());
        assert.closeTo(bounds.x, 2, 1e-9);
        assert.closeTo(bounds.y, 0, 1e-9);
        assert.closeTo(bounds.width, 8, 1e-9);
        assert.closeTo(bounds.height, 12, 1e-9);
    });

    it('approximates a perspective-warped cubic within its geometric tolerance', () => {
        const perspective = Homography.make({ a: 1, b: 0, c: 0, d: 1, e: 0, f: 0, g: 0.05, h: 0, i: 1 });
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.of(0, 0) }), Path.Command.Cubic({ control1: Point.of(0, 4), control2: Point.of(4, 4), to: Point.of(4, 0) })]);
        const warped = Option.getOrThrow(perspective.applyPath(arch, Path.Tolerance.make(1e-3)));
        const measure = PathMeasure.of(warped);
        assert.closeTo(Option.getOrThrow(measure.at(0)).point.x, 0, 1e-9);
        assert.closeTo(Option.getOrThrow(measure.at(measure.length)).point.x, 10 / 3, 1e-9);
        assert.isAtMost(Option.getOrThrow(measure.closest(Point.of(20 / 11, 30 / 11))).distance, 1e-3);
    });

    it('refuses a nonconvex homography target', () => {
        const unitQuad = Quad.fromBox(Box.make({ x: 0, y: 0, width: 10, height: 10 }));
        const bowtie = Quad.make({
            upperLeft: Point.of(0, 0),
            upperRight: Point.of(10, 10),
            lowerLeft: Point.of(0, 10),
            lowerRight: Point.of(10, 0),
        });
        assert.isTrue(Option.isNone(Homography.between(unitQuad, bowtie)));
    });

    it('refuses points and geometries that intersect a projective horizon', () => {
        const unitQuad = Quad.fromBox(Box.make({ x: 0, y: 0, width: 10, height: 10 }));
        const horizon = Homography.make({ a: 1, b: 0, c: 0, d: 1, e: 0, f: 0, g: 1, h: 0, i: -5 });
        assert.isTrue(Option.isNone(horizon.apply(Point.of(5, 0))));
        assert.isTrue(Option.isNone(horizon.applyQuad(unitQuad)));
        assert.isTrue(Option.isNone(horizon.applyPath(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 10, y2: 0 }), Path.Tolerance.make(1e-2))));
    });
});
