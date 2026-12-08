import { Match, String } from 'effect';
import { boolean } from 'paper/boolean';
import { CompoundPath, type Item, PaperScope, Path as PaperPath, use } from 'paper/core';
import { offset } from 'paper/offset';
import type { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { project } = new PaperScope().setup([1, 1]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const point = ({ x, y }: Pick<Point, 'x' | 'y'>): Point => Point.of(x, y);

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

const corner = (join?: typeof Path.Join.Type) => (join === undefined ? {} : { join: String.toLowerCase(join._tag), ...Match.valueTags(join, { Miter: ({ limit }) => ({ miterLimit: limit }), Round: () => ({}), Bevel: () => ({}) }) });

const paths = (node: Item): readonly PaperPath[] => (node instanceof PaperPath ? [node] : (node.children ?? []).flatMap(paths));

const contours = (node: Item): Path['contours'] =>
    paths(node)
        .filter(({ segments }) => segments.length > 0)
        .map(({ firstSegment, curves, closed }) => ({
            start: point(firstSegment.point),
            segments: curves.map((curve): typeof Path.Segment.Type => (curve.hasHandles() ? { _tag: 'Cubic', control1: point(curve.point1.add(curve.handle1)), control2: point(curve.point2.add(curve.handle2)), to: point(curve.point2) } : { _tag: 'Line', to: point(curve.point2) })),
            closed,
        }));

// --- [COMPOSITION] ---------------------------------------------------------------------

use(boolean, offset);

const CurveKernel = { item, contours, corner } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CurveKernel };
