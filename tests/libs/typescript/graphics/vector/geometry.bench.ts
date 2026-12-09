import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Number, Option, Struct } from 'effect';
import { compose, scale, translate } from 'transformation-matrix';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIXED_PATH = Path.fromCommands([
    Path.Command.Move({ to: Point.of(0, 0) }),
    ...Array.makeBy(300, (index) => (index % 5 === 0 ? Path.Command.Cubic({ control1: Point.of(index + 0.3, index + 2), control2: Point.of(index + 0.7, index - 2), to: Point.of(index + 1, Math.sin(index) * 10) }) : Path.Command.Line({ to: Point.of(index + 1, Math.sin(index) * 10) }))),
    Path.Command.Close(),
]);
const RING = Array.makeBy(400, (index) => Point.polar((index / 400) * Math.PI * 2, 100 + (index % 5) * 10));
const POLYGON_PATH = Path.fromPolygons([RING]);
const CUBIC_LINE_PATH = Path.fromBeziers([Array.window([...RING, Array.headNonEmpty(RING)], 2).map(([from, to]) => [Point.toTuple(from), Point.toTuple(from), Point.toTuple(to), Point.toTuple(to)])]);
const POINTS = Array.makeBy(2000, (index) => Point.of(Math.cos(index) * 100, Math.sin(index) * 100));
const AFFINE = Transform.make(compose(translate(12, -8), scale(1.5, 0.75)));
const EXTENTS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/vector hot paths', () => {
    it('computes Path.bounds directly without allocating toBeziers or Line tuples', async ({ bench }) => {
        const result = await bench.compare(
            bench('Path.bounds (direct)', () => POLYGON_PATH.bounds()),
            bench('Path.bounds (toBeziers/Point.fromTuple baseline)', () => Box.fromPoints([POLYGON_PATH.contours[0]?.start ?? Point.zero, ...POLYGON_PATH.toBeziers().flat().flat().map(Point.fromTuple)])),
            { iterations: 30, warmupIterations: 5 },
        );
        expect(result.get('Path.bounds (direct)')).toBeFasterThan(result.get('Path.bounds (toBeziers/Point.fromTuple baseline)'));
    });

    it('transforms paths via direct Segment.match faster than segmentPoints/curveToSegment', async ({ bench }) => {
        const result = await bench.compare(
            bench('Path.transform (direct)', () => MIXED_PATH.transform(AFFINE)),
            bench('Path.transform (segmentPoints/Option baseline)', () =>
                Path.make({
                    contours: MIXED_PATH.contours.map(({ start, segments, closed }) => ({
                        start: AFFINE.apply(start),
                        segments: segments.map((segment) => {
                            const points = Path.Segment.match(segment, {
                                Line: ({ to }) => [to],
                                Quad: ({ control, to }) => [control, to],
                                Cubic: ({ control1, control2, to }) => [control1, control2, to],
                            }).map((point) => AFFINE.apply(point));
                            return Option.liftPredicate(points, (items): items is [Point, Point, Point] => items.length === 3).pipe(
                                Option.map(([control1, control2, to]) => Path.Command.Cubic({ control1, control2, to })),
                                Option.orElse(() =>
                                    Option.map(
                                        Option.liftPredicate(points, (items): items is [Point, Point] => items.length === 2),
                                        ([control, to]) => Path.Command.Quad({ control, to }),
                                    ),
                                ),
                                Option.getOrElse(() => Path.Command.Line({ to: points.at(-1) ?? Point.zero })),
                            );
                        }),
                        closed,
                    })),
                })),
            { iterations: 30, warmupIterations: 5 },
        );
        expect(result.get('Path.transform (direct)')).toBeFasterThan(result.get('Path.transform (segmentPoints/Option baseline)'));
    });

    it('flattens line-heavy polygons via Line fast path faster than Bezier flattening fallback', async ({ bench }) => {
        const result = await bench.compare(
            bench('Path.flatten (Line fast path)', () => POLYGON_PATH.flatten(0.1)),
            bench('Path.flatten (Bezier fallback)', () => CUBIC_LINE_PATH.flatten(0.1)),
            { iterations: 30, warmupIterations: 5 },
        );
        expect(result.get('Path.flatten (Line fast path)')).toBeFasterThan(result.get('Path.flatten (Bezier fallback)'));
    });

    it('computes Box.fromPoints in a single pass faster than per-point Extents allocation', async ({ bench }) => {
        const result = await bench.compare(
            bench('Box.fromPoints (single-pass)', () => Box.fromPoints(POINTS)),
            bench('Box.fromPoints (Extents.combineAll baseline)', () =>
                Option.map(
                    Option.liftPredicate(
                        Array.fromIterable(POINTS).map(({ x, y }) => ({ minX: x, minY: y, maxX: x, maxY: y })),
                        Array.isReadonlyArrayNonEmpty,
                    ),
                    (all) => Box.fromBounds(EXTENTS.combineAll(all)),
                )),
            { iterations: 50, warmupIterations: 10 },
        );
        expect(result.get('Box.fromPoints (single-pass)')).toBeFasterThan(result.get('Box.fromPoints (Extents.combineAll baseline)'));
    });
});
