import { Array, Match, Predicate, String } from 'effect';
import { getBoundingBox, isReallyPoint } from 'flo-bezier3';
import { type PathValues, simplify } from 'paper/smoothing';
import type { Path } from '#/path';
import { Point } from '#/primitives/point';

// --- [OPERATIONS] ----------------------------------------------------------------------

const contours = (source: readonly PathValues[]): Path['contours'] =>
    source.flatMap(({ segments, closed }) => {
        const vertices = segments.map((segment) => {
            const [point = [], handleIn = [], handleOut = []] = Array.every(segment, Predicate.isNumber) ? Array.chunksOf(segment, 2) : segment.map((coordinates) => coordinates ?? []);
            return { point: Point.fromTuple(point), handleIn: Point.fromTuple(handleIn), handleOut: Point.fromTuple(handleOut) };
        });
        return Array.isArrayNonEmpty(vertices)
            ? [
                  {
                      start: Array.headNonEmpty(vertices).point,
                      segments: Array.window(closed ? [...vertices, Array.headNonEmpty(vertices)] : vertices, 2).map(([from, to]): typeof Path.Segment.Type =>
                          Point.distance(from.handleOut, Point.zero) === 0 && Point.distance(to.handleIn, Point.zero) === 0 ? { _tag: 'Line', to: to.point } : { _tag: 'Cubic', control1: Point.add(from.point, from.handleOut), control2: Point.add(to.point, to.handleIn), to: to.point },
                      ),
                      closed,
                  },
              ]
            : [];
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const CurveKernel = {
    bounds: (curve: number[][]) => {
        const [[minX = 0, minY = 0] = [], [maxX = minX, maxY = minY] = []] = getBoundingBox(curve);
        return { minX, minY, maxX, maxY };
    },
    drawn: (curves: readonly number[][][]) => curves.flatMap((points, segment) => (isReallyPoint(points) ? [] : [{ points, segment }])),
    values: (drawn: Path['contours']): PathValues[] =>
        drawn.map(({ start, segments, closed }) => {
            const [last, vertices] = Array.mapAccum(segments, { point: start, handleIn: Point.zero }, (vertex, segment) => {
                const { handleOut, handleIn } = Match.valueTags(segment, {
                    Line: () => ({ handleOut: Point.zero, handleIn: Point.zero }),
                    Quad: ({ control, to }) => ({ handleOut: Point.scale(Point.subtract(control, vertex.point), 2 / 3), handleIn: Point.scale(Point.subtract(control, to), 2 / 3) }),
                    Cubic: ({ control1, control2, to }) => ({ handleOut: Point.subtract(control1, vertex.point), handleIn: Point.subtract(control2, to) }),
                });
                return [
                    { point: segment.to, handleIn },
                    { ...vertex, handleOut },
                ];
            });
            const seamed = closed && Array.isArrayNonEmpty(vertices) && Point.distance(last.point, start) === 0;
            return { segments: (seamed ? Array.modifyHeadNonEmpty(vertices, (first) => ({ ...first, handleIn: last.handleIn })) : [...vertices, { ...last, handleOut: Point.zero }]).map(({ point, handleIn, handleOut }) => [Point.toTuple(point), Point.toTuple(handleIn), Point.toTuple(handleOut)]), closed };
        }),
    contours,
    corner: (join?: typeof Path.Join.Type) => (join === undefined ? {} : { join: String.toLowerCase(join._tag), ...Match.valueTags(join, { Miter: ({ limit }) => ({ miterLimit: limit }), Round: () => ({}), Bevel: () => ({}) }) }),
    fit: (run: readonly Point[], tolerance: typeof Path.Tolerance.Type): Path['contours'] => contours([simplify({ segments: run.map(Point.toTuple), closed: false }, { tolerance: tolerance ** 2 })]),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurveKernel };
