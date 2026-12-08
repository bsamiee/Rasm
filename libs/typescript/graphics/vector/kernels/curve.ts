import paper from 'paper';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const scope = new paper.PaperScope();
scope.setup(new scope.Size(1, 1));

// --- [OPERATIONS] ----------------------------------------------------------------------

const point = ({ x, y }: paper.Point): Point => Point.of(x, y);

const item = (path: Path, fillRule?: typeof Path.FillRule.Type): paper.CompoundPath => {
    const compound = new scope.CompoundPath({ insert: false, fillRule });
    path.contours.forEach(({ start, segments, closed }) => {
        compound.moveTo(start);
        segments.forEach(
            Path.Segment.match({
                Line: ({ to }) => {
                    compound.lineTo(to);
                },
                Quad: ({ control, to }) => {
                    compound.quadraticCurveTo(control, to);
                },
                Cubic: ({ control1, control2, to }) => {
                    compound.cubicCurveTo(control1, control2, to);
                },
            }),
        );
        if (closed) {
            compound.closePath();
        }
    });
    return compound;
};

const corner = (join?: typeof Path.Join.Type) => (join === undefined ? {} : Path.Join.match(join, { Miter: ({ limit }) => ({ join: 'miter', miterLimit: limit }), Round: () => ({ join: 'round' }), Bevel: () => ({ join: 'bevel' }) }));

const paths = (node: paper.Item): readonly paper.Path[] => (node instanceof scope.Path ? [node] : node.children.flatMap(paths));

const path = (node: paper.Item): Path =>
    Path.make({
        contours: paths(node)
            .filter(({ segments }) => segments.length > 0)
            .map(({ firstSegment, curves, closed }) => ({
                start: point(firstSegment.point),
                segments: curves.map((curve) => {
                    const [, control1 = curve.segment1.point, control2 = curve.segment2.point] = curve.points;
                    return curve.hasHandles() ? Path.Segment.cases.Cubic.make({ control1: point(control1), control2: point(control2), to: point(curve.segment2.point) }) : Path.Segment.cases.Line.make({ to: point(curve.segment2.point) });
                }),
                closed,
            })),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const CurveKernel = { item, path, corner } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurveKernel };
