import { areaPaths, FillRule, minkowskiDiff, minkowskiSum, type Path64, reversePaths, scalePaths64, translatePaths, union } from 'clipper2-ts';
import { Array, Schema } from 'effect';
import { IntegerGrid } from '#/constructions/integer-grid';
import { Path } from '#/path';
import { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const OPERATIONS = { sum: { sweep: minkowskiSum, sign: 1 }, difference: { sweep: minkowskiDiff, sign: -1 } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRegion = Schema.is(Region);

const minkowski = (subject: Region | Path, pattern: Region, { tolerance, operation = 'sum' }: { readonly tolerance: typeof Path.Tolerance.Type; readonly operation?: keyof typeof OPERATIONS }): Region => {
    const { sweep, sign } = OPERATIONS[operation];
    const grid = new IntegerGrid(pattern.path, isRegion(subject) ? subject.path : subject);
    const traced = (path: Path) => grid.toInteger(path.flatten(tolerance));
    const solids = (region: Region) =>
        region.components().map(({ path }) => {
            const rings = traced(path);
            return { filled: true, closed: true, rings: areaPaths(rings) < 0 ? reversePaths(rings) : rings };
        });
    const lines = (path: Path) => Array.zipWith(path.contours, traced(path), ({ closed }, ring) => ({ filled: false, closed, rings: [ring] }));
    const moved = (rings: Path64[], towards: Path64[], factor: number) => Array.fromNullishOr(towards[0]?.[0]).flatMap(({ x, y }) => translatePaths(rings, factor * x, factor * y));
    const swept = Array.cartesian(solids(pattern), isRegion(subject) ? solids(subject) : lines(subject)).flatMap(([shape, target]) => [
        ...Array.cartesian(shape.rings, target.rings).flatMap(([ring, boundary]) => sweep(ring, boundary, target.closed)),
        ...(target.filled ? moved(target.rings, shape.rings, sign) : []),
        ...moved(scalePaths64(shape.rings, sign), target.rings, 1),
    ]);
    return Region.of(Path.fromPolygons(grid.fromInteger(union(swept, FillRule.NonZero))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { minkowski };
