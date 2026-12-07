import { FillRule } from 'clipper2-ts';
import { Array, Filter, Number, Option, Struct } from 'effect';
import { Box } from '#/box';
import { Path } from '#/path';
import type { Point } from '#/point';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Clipper = {
    fillRules: { evenodd: FillRule.EvenOdd, nonzero: FillRule.NonZero, positive: FillRule.Positive, negative: FillRule.Negative },
    metrics: (paths: readonly Path[], options: { readonly extraBox?: Box; readonly pad?: number; readonly minFeature?: number; readonly tolerance?: number | undefined; readonly precision?: number | undefined } = {}) => {
        const { minX, minY, maxX, maxY, width, height } = Option.getOrElse(Box.unionAll([...paths.flatMap((path) => Option.toArray(path.bounds())), ...Array.fromNullishOr(options.extraBox)]), () => Box.zero);
        const pad = Math.abs(options.pad ?? 0);
        const reach = Math.max(Math.abs(minX), Math.abs(minY), Math.abs(maxX), Math.abs(maxY)) + pad;
        const span = Math.max(width, height, pad);
        const detail = Number.ReducerMin.combineAll([span > 0 ? span : reach, options.minFeature ?? 0].filter((value) => value > 0));
        return {
            precision: Number.clamp(options.precision ?? Number.clamp(Math.ceil(6 - Math.log10(detail)), { minimum: 0, maximum: Math.floor(13 - Math.log10(reach)) }), { minimum: -8, maximum: 8 }),
            tolerance: options.tolerance ?? Number.clamp(detail * 1e-3, { minimum: 1e-6, maximum: 0.25 }),
        };
    },
    toPaths: (path: Path, tolerance: number, minClosed = 3) => {
        const [closed, open] = Array.partition(path.flatten(tolerance), Filter.fromPredicate(Struct.get('closed')));
        return { closed: closed.filter(({ points }) => points.length >= minClosed).map(({ points }) => [...points]), open: open.filter(({ points }) => points.length >= 2).map(({ points }) => [...points]) };
    },
    fromPaths: (paths: readonly (readonly Point[])[], closed = true): Path =>
        Path.fromPolygons(
            paths.filter((ring) => ring.length >= (closed ? 3 : 2)),
            closed,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clipper };
