import { areaPaths, FillRule, minkowskiDiff, minkowskiSum, reversePaths, scalePaths64, translatePaths, union } from 'clipper2-ts';
import { Array } from 'effect';
import { IntegerGrid } from '#/constructions/integer-grid';
import { Path } from '#/path';
import { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const OPERATIONS = { sum: { sweep: minkowskiSum, sign: 1 }, difference: { sweep: minkowskiDiff, sign: -1 } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const minkowski = (region: Region, pattern: Region, { tolerance, operation = 'sum' }: { readonly tolerance: typeof Path.Tolerance.Type; readonly operation?: keyof typeof OPERATIONS }): Region => {
    const { sweep, sign } = OPERATIONS[operation];
    const grid = new IntegerGrid(pattern.path, region.path);
    const solids = (solid: Region) =>
        solid.components().flatMap(({ path }) => {
            const traced = grid.toInteger(path.flatten(tolerance));
            const rings = areaPaths(traced) < 0 ? reversePaths(traced) : traced;
            return Array.fromNullishOr(rings[0]?.[0]).map((anchor) => ({ rings, anchor }));
        });
    const swept = Array.cartesian(solids(pattern), solids(region)).flatMap(([shape, target]) => [
        ...Array.cartesian(shape.rings, target.rings).flatMap(([ring, boundary]) => sweep(ring, boundary, true)),
        ...translatePaths(target.rings, sign * shape.anchor.x, sign * shape.anchor.y),
        ...translatePaths(scalePaths64(shape.rings, sign), target.anchor.x, target.anchor.y),
    ]);
    return Region.of(Path.fromPolygons(grid.fromInteger(union(swept, FillRule.NonZero))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { minkowski };
