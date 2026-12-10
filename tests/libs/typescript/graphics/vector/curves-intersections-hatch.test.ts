import { assert, describe, it } from '@effect/vitest';
import { Hatch } from '@rasm/vector/painting/hatch';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Intersection } from '@rasm/vector/queries/intersection';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Array, Option, Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/vector flattening and arc precision', () => {
    it('preserves the cusp of a cubic within the requested flattening tolerance', () => {
        const cusp = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(3, 1), control2: Point.of(0, 1), to: Point.of(3, 0) })]);
        const flat = PathMeasure.of(cusp.flatten(Path.Tolerance.make(1e-4)));
        assert.isAtMost(Option.getOrThrow(flat.closest(Point.of(1.5, 0.75))).distance, 1e-4);
        assert.isAtMost(Option.getOrThrow(flat.closest(Point.of(1.3125, 0.5625))).distance, 1e-4);
        assert.isAtMost(Option.getOrThrow(flat.closest(Point.of(1.6875, 0.5625))).distance, 1e-4);
    });

    it('keeps both reversals of a collinear backtracking cubic', () => {
        const cubic = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(10, 0), control2: Point.of(-10, 0), to: Point.zero })]);
        const flat = cubic.flatten(Path.Tolerance.make(1e-5));
        const bounds = Option.getOrThrow(flat.bounds());
        assert.closeTo(bounds.minX, -5 / Math.sqrt(3), 1e-5);
        assert.closeTo(bounds.maxX, 5 / Math.sqrt(3), 1e-5);
        assert.closeTo(PathMeasure.of(flat).length, 20 / Math.sqrt(3), 4e-5);
    });

    it('keeps the reversal of a collinear backtracking quadratic', () => {
        const quad = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Quad({ control: Point.of(10, 0), to: Point.of(5, 0) })]);
        const flat = quad.flatten(Path.Tolerance.make(1e-5));
        assert.closeTo(Option.getOrThrow(flat.bounds()).maxX, 20 / 3, 1e-5);
        assert.closeTo(PathMeasure.of(flat).length, 25 / 3, 2e-5);
    });

    it('approximates round offset joins within binary32 radial precision', () => {
        const square = Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 20 }));
        const rounded = square.offset(10, Path.Join.cases.Round.make({}));
        assert.closeTo(rounded.area(), 400 + 800 + Math.PI * 100, 1e-4);
        const outline = PathMeasure.of(rounded.path);
        Array.makeBy(33, (i) => (i * Math.PI) / 64).forEach((angle) => {
            const onCircle = Point.of(20 + 10 * Math.cos(angle), 20 + 10 * Math.sin(angle));
            assert.isAtMost(Option.getOrThrow(outline.closest(onCircle)).distance, 10 * 2 ** -24);
        });
    });

    it('approximates round stroke caps within binary32 radial precision', () => {
        const line = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
        const capped = Stroke.make({ width: 20, cap: 'round' }).outline(line);
        assert.closeTo(capped.area(), 400 + Math.PI * 100, 1e-4);
        const outline = PathMeasure.of(capped.path);
        Array.makeBy(33, (i) => ((i - 16) * Math.PI) / 32).forEach((angle) => {
            const onCircle = Point.of(20 + 10 * Math.cos(angle), 10 * Math.sin(angle));
            assert.isAtMost(Option.getOrThrow(outline.closest(onCircle)).distance, 10 * 2 ** -24);
        });
    });
});

describe('@rasm/vector path geometry', () => {
    it('discards interior points from a convex hull and preserves all extreme vertices', () => {
        const hull = Path.convexHull([Point.of(0, 0), Point.of(10, 0), Point.of(10, 10), Point.of(0, 10), Point.of(5, 5), Point.of(3, 7)]);
        assert.closeTo(Region.of(hull).area(), 100, 1e-9);
        const corners = Option.getOrThrow(Array.head(hull.toPolygons()));
        assert.sameDeepMembers(
            Array.dedupeWith(corners, (a, b) => Point.distance(a, b) === 0),
            [Point.zero, Point.of(10, 0), Point.of(10, 10), Point.of(0, 10)],
        );
    });

    it('simplifies a collinear polyline without shortening it or moving its endpoints', () => {
        const line = Path.fromPolygons([[Point.zero, Point.of(2, 0), Point.of(5, 0), Point.of(8, 0), Point.of(10, 0)]], false);
        const simplified = line.simplify(Path.Tolerance.make(1e-2));
        assert.deepStrictEqual(simplified.toPolygons(), [[Point.zero, Point.of(10, 0)]]);
    });

    it('bounds the actual cubic, not its control polygon', () => {
        const arch = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(0, 12), control2: Point.of(10, 12), to: Point.of(10, 0) })]);
        assert.closeTo(Option.getOrThrow(arch.bounds()).maxY, 9, 1e-9);
    });

    it('refuses differently structured paths until equalized and preserves endpoint geometry', () => {
        const tri = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(5, 10)]]);
        const sq = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 });
        assert.strictEqual(Path.interpolate(tri, sq, 0.5).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Refused');

        const [eqA, eqB] = Result.getOrThrow(Path.equalize(tri, sq));
        assert.closeTo(Region.of(eqA).area(), 50, 1e-6);
        assert.closeTo(Region.of(eqB).area(), 100, 1e-6);
        const mid = Result.getOrThrow(Path.interpolate(eqA, eqB, 0.5));
        assert.isAbove(Region.of(mid).area(), 50);
        assert.isBelow(Region.of(mid).area(), 100);
    });

    it('interpolates endpoints and controls at an asymmetric fraction', () => {
        const a = Path.fromCommands([Path.Command.Move({ to: Point.of(0, 4) }), Path.Command.Quad({ control: Point.of(4, 8), to: Point.of(8, 16) })]);
        const b = Path.fromCommands([Path.Command.Move({ to: Point.of(8, 0) }), Path.Command.Quad({ control: Point.of(0, 4), to: Point.of(16, 8) })]);
        const mid = Result.getOrThrow(Path.interpolate(a, b, 0.25));
        assert.deepStrictEqual(mid.contours, [{ start: Point.of(2, 3), segments: [Path.Command.Quad({ control: Point.of(3, 7), to: Point.of(10, 14) })], closed: false }]);
    });

    it('has no sample or nearest point on an empty path', () => {
        const measure = PathMeasure.of(Path.empty);
        assert.strictEqual(measure.length, 0);
        assert.isTrue(Option.isNone(measure.at(0)));
        assert.isTrue(Option.isNone(measure.closest(Point.zero)));
    });

    it('slices a closed contour across its seam in traversal order', () => {
        const rect = Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 });
        const contour = Option.getOrThrow(Array.head(PathMeasure.of(rect).contours));
        const wrapped = PathMeasure.of(contour.slice(35, 5));
        assert.closeTo(wrapped.length, 10, 1e-6);
        assert.deepStrictEqual(Option.getOrThrow(wrapped.at(0)).point, Point.of(0, 5));
        assert.deepStrictEqual(Option.getOrThrow(wrapped.at(5)).point, Point.zero);
        assert.deepStrictEqual(Option.getOrThrow(wrapped.at(10)).point, Point.of(5, 0));
    });

    it('samples and slices a multi-contour path without adding a connector', () => {
        const twoLines = Path.concat(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 10, y2: 0 }), Path.fromShape({ _tag: 'Line', x1: 0, y1: 10, x2: 10, y2: 10 }));
        const measure = PathMeasure.of(twoLines);
        assert.strictEqual(measure.length, 20);
        const at15 = Option.getOrThrow(measure.at(15));
        assert.strictEqual(at15.contour, 1);
        assert.deepStrictEqual(at15.point, Point.of(5, 10));
        assert.deepStrictEqual(measure.slice([5, 15]).toPolygons(), [
            [Point.of(5, 0), Point.of(10, 0)],
            [Point.of(0, 10), Point.of(5, 10)],
        ]);
    });
});

describe('@rasm/vector intersections', () => {
    it('reports the crossing location and each curve parameter', () => {
        const a = Path.fromShape({ _tag: 'Line', x1: 0, y1: 5, x2: 20, y2: 5 });
        const b = Path.fromShape({ _tag: 'Line', x1: 5, y1: 0, x2: 5, y2: 10 });
        assert.deepStrictEqual(Intersection.between(a, b), [{ _tag: 'Crossing', point: Point.of(5, 5), first: { contour: 0, segment: 0, t: 0.25 }, second: { contour: 0, segment: 0, t: 0.5 } }]);
    });

    it('distinguishes touching endpoints from crossings', () => {
        const a = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 5, y2: 0 });
        const b = Path.fromShape({ _tag: 'Line', x1: 5, y1: 0, x2: 5, y2: 5 });
        assert.deepStrictEqual(Intersection.between(a, b), [{ _tag: 'Endpoint', point: Point.of(5, 0), first: { contour: 0, segment: 0, t: 1 }, second: { contour: 0, segment: 0, t: 0 } }]);
    });

    it('reports both ends of an overlapping segment', () => {
        const a = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 10, y2: 0 });
        const b = Path.fromShape({ _tag: 'Line', x1: 4, y1: 0, x2: 14, y2: 0 });
        const overlaps = Intersection.between(a, b);
        assert.strictEqual(overlaps.length, 1);
        const overlap = Option.getOrThrow(Array.findFirst(overlaps, Intersection.guards.Overlap));
        assert.sameDeepMembers([overlap.start.point, overlap.end.point], [Point.of(4, 0), Point.of(10, 0)]);
    });

    it('reports self-crossings without reporting adjacent segment joints', () => {
        const bowtie = Path.fromShape({ _tag: 'Polygon', points: [Point.zero, Point.of(10, 10), Point.of(10, 0), Point.of(0, 10)] });
        assert.deepStrictEqual(Intersection.within(bowtie), [{ _tag: 'Crossing', point: Point.of(5, 5), first: { contour: 0, segment: 0, t: 0.5 }, second: { contour: 0, segment: 2, t: 0.5 } }]);
    });

    it('reports a degenerate self-intersection at a cusp', () => {
        const cusp = Path.fromCommands([Path.Command.Move({ to: Point.zero }), Path.Command.Cubic({ control1: Point.of(3, 1), control2: Point.of(0, 1), to: Point.of(3, 0) })]);
        assert.deepStrictEqual(Intersection.within(cusp), [{ _tag: 'Degenerate', point: Point.of(1.5, 0.75), first: { contour: 0, segment: 0, t: 0.5 }, second: { contour: 0, segment: 0, t: 0.5 } }]);
    });
});

describe('@rasm/vector hatch patterns', () => {
    it('decodes PAT angles in degrees, signed offsets and dashes, and descriptions', () => {
        const patterns = Schema.decodeSync(Hatch.Pat)('; comment\n*ANSI31, Iron and brick\n45, 1,2, -.25,.5, 2,-1,0\n');
        const hatch = Option.getOrThrow(Option.fromUndefinedOr(patterns['ANSI31']));
        const family = Option.getOrThrow(Array.head(hatch.families));
        assert.closeTo(family.angle, Math.PI / 4, 1e-12);
        assert.deepStrictEqual(family.origin, Point.of(1, 2));
        assert.deepStrictEqual(family.offset, Point.of(-0.25, 0.5));
        assert.deepStrictEqual(family.dashes, [2, -1, 0]);
        assert.strictEqual(hatch.description, 'Iron and brick');
        assert.deepStrictEqual(Schema.decodeSync(Hatch.Pat)(Schema.encodeSync(Hatch.Pat)(patterns)), patterns);
    });

    it.each(['0, 0,0, 0,1\n', '*ZERO\n0, 0,0, 0,0\n', '*BAD\n0, 0,0, 0,1, 0,0\n'])('rejects the invalid PAT definition %s', (text) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Hatch.Pat)(text)));
    });

    it('clips a repeating dash pattern and preserves phase across all parallel hatch lines', () => {
        const hatch = Hatch.make({ families: [{ angle: 0, origin: Point.of(0, 1), offset: Point.of(0, 2), dashes: [2, -2] }] });
        const region = Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 10, height: 10 }));
        const spans = hatch
            .fill(region)
            .toPolygons()
            .map((line) => line.toSorted((a, b) => a.x - b.x));
        const expected = Array.makeBy(5, (row) => 1 + 2 * row).flatMap((y) => Array.makeBy(3, (col) => [Point.of(4 * col, y), Point.of(4 * col + 2, y)]));
        assert.sameDeepMembers(spans, expected);
    });
});
