import { Match, String } from 'effect';
import paper from 'paper';
import type { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const scope = new paper.PaperScope();
scope.setup(new scope.Size(1, 1));

// --- [OPERATIONS] ----------------------------------------------------------------------

const point = ({ x, y }: paper.Point): Point => Point.of(x, y);

const item = (contours: Path['contours'], fillRule?: typeof Path.FillRule.Type): paper.CompoundPath => {
    const compound = new scope.CompoundPath({ insert: false, fillRule });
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

const corner = (join?: typeof Path.Join.Type) => (join === undefined ? {} : { join: String.toLowerCase(join._tag), ...Match.valueTags(join, { Miter: ({ limit }) => ({ miterLimit: limit }), Round: () => ({}), Bevel: () => ({}) }) });

const paths = (node: paper.Item): readonly paper.Path[] => (node instanceof scope.Path ? [node] : node.children.flatMap(paths));

const contours = (node: paper.Item): Path['contours'] =>
    paths(node)
        .filter(({ segments }) => segments.length > 0)
        .map(({ firstSegment, curves, closed }) => ({
            start: point(firstSegment.point),
            segments: curves.map((curve): typeof Path.Segment.Type => (curve.hasHandles() ? { _tag: 'Cubic', control1: point(curve.point1.add(curve.handle1)), control2: point(curve.point2.add(curve.handle2)), to: point(curve.point2) } : { _tag: 'Line', to: point(curve.point2) })),
            closed,
        }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const CurveKernel = { item, contours, corner } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurveKernel };
