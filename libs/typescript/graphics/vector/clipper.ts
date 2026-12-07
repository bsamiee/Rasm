import { FillRule, JoinType } from 'clipper2-ts';
import { Array, Filter, Number, Option } from 'effect';
import { Box } from '#/box';
import { Path } from '#/path';
import type { Point } from '#/point';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Clipper = {
    fillRules: {
        evenodd: FillRule.EvenOdd,
        nonzero: FillRule.NonZero,
        positive: FillRule.Positive,
        negative: FillRule.Negative,
    },
    joinTypes: {
        miter: JoinType.Miter,
        square: JoinType.Square,
        bevel: JoinType.Bevel,
        round: JoinType.Round,
    },
    adaptiveMetrics: (paths: readonly Path[], options?: { readonly extraBox?: Box; readonly pad?: number }): { readonly precision: number; readonly tolerance: number } =>
        Option.match(Box.unionAll([...paths.flatMap((path) => Option.toArray(path.bounds())), ...Array.fromNullishOr(options?.extraBox)]), {
            onNone: () => ({ precision: 6, tolerance: 0.25 }),
            onSome: (box) => {
                const pad = options?.pad ?? 0;
                const maxCoord = Math.max(Math.abs(box.minX), Math.abs(box.minY), Math.abs(box.maxX), Math.abs(box.maxY)) + pad;
                const span = Math.max(box.width, box.height, pad);
                const scaleRef = span > 0 ? span : maxCoord;
                return {
                    precision: Math.max(0, Math.min(8, scaleRef === 0 ? 6 : Math.ceil(6 - Math.log10(scaleRef)), maxCoord <= 1 ? 8 : Math.floor(13 - Math.log10(maxCoord)))),
                    tolerance: span > 0 ? Number.clamp(span * 1e-3, { minimum: 1e-6, maximum: 0.25 }) : 0.25,
                };
            },
        }),
    toPaths: (path: Path, tolerance: number, closedOnly: boolean): Point[][] =>
        path
            .flatten(tolerance)
            .filter((contour) => (!closedOnly || contour.closed) && contour.points.length >= (closedOnly ? 3 : 2))
            .map(({ points }) => [...points]),
    partitionPaths: (path: Path, tolerance: number, minClosed = 3): { readonly closed: Point[][]; readonly open: Point[][] } => {
        const [closed, open] = Array.partition(
            path.flatten(tolerance),
            Filter.fromPredicate((contour) => contour.closed),
        );
        return {
            closed: closed.filter(({ points }) => points.length >= minClosed).map(({ points }) => [...points]),
            open: open.filter(({ points }) => points.length >= 2).map(({ points }) => [...points]),
        };
    },
    fromPaths: (paths: readonly (readonly Point[])[], closed: boolean): Path => Path.concat(...paths.filter((ring) => ring.length >= (closed ? 3 : 2)).map((ring) => Path.fromPolygon(ring, closed))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clipper };
