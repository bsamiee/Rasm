import { Array, Match, Predicate, String } from 'effect';
import { boolean, type PathValues } from 'paper/boolean';
import { CompoundPath, Item, PaperScope, Path as PaperPath, use } from 'paper/core';
import { offset } from 'paper/offset';
import { simplify } from 'paper/smoothing';
import type { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { project } = new PaperScope().setup([1, 1]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const item = (contours: Path['contours'], fillRule?: typeof Path.FillRule.Type): CompoundPath => {
    const compound = new CompoundPath({ project, insert: false, ...(fillRule === undefined ? {} : { fillRule }) });
    contours.forEach(({ start, segments, closed }) => {
        compound.moveTo(start);
        segments.forEach((segment) => {
            Match.valueTags(segment, {
                Line: ({ to }) => {
                    compound.lineTo(to);
                },
                Quad: ({ control, to }) => {
                    compound.quadraticCurveTo(control, to);
                },
                Cubic: ({ control1, control2, to }) => {
                    compound.cubicCurveTo(control1, control2, to);
                },
            });
        });
        if (closed) {
            compound.closePath();
        }
    });
    return compound;
};

const values = (contours: Path['contours']): PathValues[] =>
    contours.map(({ start, segments, closed }) => {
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
        return {
            segments: (seamed ? Array.modifyHeadNonEmpty(vertices, (first) => ({ ...first, handleIn: last.handleIn })) : [...vertices, { ...last, handleOut: Point.zero }]).map(({ point, handleIn, handleOut }) => [Point.toTuple(point), Point.toTuple(handleIn), Point.toTuple(handleOut)]),
            closed,
        };
    });

const corner = (join?: typeof Path.Join.Type) => (join === undefined ? {} : { join: String.toLowerCase(join._tag), ...Match.valueTags(join, { Miter: ({ limit }) => ({ miterLimit: limit }), Round: () => ({}), Bevel: () => ({}) }) });

const paths = (node: Item): readonly PaperPath[] => (node instanceof PaperPath ? [node] : (node.children ?? []).flatMap(paths));

const contours = (source: Item | readonly PathValues[]): Path['contours'] =>
    (source instanceof Item
        ? paths(source).map(({ segments, closed }) => ({ vertices: segments.map(({ point, handleIn, handleOut }) => ({ point: Point.of(point.x, point.y), handleIn: Point.of(handleIn.x, handleIn.y), handleOut: Point.of(handleOut.x, handleOut.y) })), closed }))
        : source.map(({ segments, closed }) => ({
              vertices: segments.map((segment) => {
                  const [point = [], handleIn = [], handleOut = []] = Array.every(segment, Predicate.isNumber) ? Array.chunksOf(segment, 2) : segment.map((coordinates) => coordinates ?? []);
                  return { point: Point.fromTuple(point), handleIn: Point.fromTuple(handleIn), handleOut: Point.fromTuple(handleOut) };
              }),
              closed,
          }))
    ).flatMap(({ vertices, closed }) =>
        Array.isArrayNonEmpty(vertices)
            ? [
                  {
                      start: Array.headNonEmpty(vertices).point,
                      segments: Array.window(closed ? [...vertices, Array.headNonEmpty(vertices)] : vertices, 2).map(([from, to]): typeof Path.Segment.Type =>
                          Point.distance(from.handleOut, Point.zero) === 0 && Point.distance(to.handleIn, Point.zero) === 0 ? { _tag: 'Line', to: to.point } : { _tag: 'Cubic', control1: Point.add(from.point, from.handleOut), control2: Point.add(to.point, to.handleIn), to: to.point },
                      ),
                      closed,
                  },
              ]
            : [],
    );

const fit = (source: Path['contours'], tolerance: typeof Path.Tolerance.Type): Path['contours'] => contours(values(source).map((path) => simplify(path, { tolerance: tolerance ** 2 })));

// --- [COMPOSITION] ---------------------------------------------------------------------

use(boolean, offset);

const CurveKernel = { item, values, contours, corner, fit } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurveKernel };
