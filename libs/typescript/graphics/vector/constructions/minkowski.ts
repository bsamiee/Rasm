import { areaPaths, FillRule, InternalClipper, minkowskiDiff, minkowskiSum, type Path64, reversePaths, scalePaths64, scalePathsD, translatePaths, union } from 'clipper2-ts';
import { Array, Result, Schema } from 'effect';
import { VectorError } from '#/errors';
import { Path } from '#/path';
import { Point } from '#/primitives/point';
import { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const OPERATIONS = { sum: { sweep: minkowskiSum, sign: 1 }, difference: { sweep: minkowskiDiff, sign: -1 } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRegion = Schema.is(Region);
const decodeTolerance = Schema.decodeResult(Path.Tolerance);

const minkowski = (subject: Region | Path, pattern: Region, { tolerance, operation = 'sum' }: { readonly tolerance: typeof Path.Tolerance.Type; readonly operation?: keyof typeof OPERATIONS }): Result.Result<Region, VectorError> =>
    decodeTolerance(tolerance).pipe(
        Result.mapError(VectorError.from({ _tag: 'InvalidArgument' }, 'Minkowski tolerance')),
        Result.map((fine) => {
            const { sweep, sign } = OPERATIONS[operation];
            const { magnitude } = Path.concat(pattern.path, isRegion(subject) ? subject.path : subject);
            const scale = magnitude > 0 ? 10 ** Math.floor(Math.log10(InternalClipper.maxCoordForSafeAreaProduct / (2 * magnitude))) : 1;
            const flattenToInteger = (path: Path) => scalePaths64(path.flatten(fine).toPolygons(), scale);
            const solids = (region: Region) =>
                region.components().map(({ path }) => {
                    const rings = flattenToInteger(path);
                    return { filled: true, closed: true, rings: areaPaths(rings) < 0 ? reversePaths(rings) : rings };
                });
            const lines = (path: Path) => Array.zipWith(path.contours, flattenToInteger(path), ({ closed }, ring) => ({ filled: false, closed, rings: [ring] }));
            const translateBy = (rings: Path64[], towards: Path64[], factor: number) => Array.fromNullishOr(towards[0]?.[0]).flatMap(({ x, y }) => translatePaths(rings, factor * x, factor * y));
            const swept = Array.cartesian(solids(pattern), isRegion(subject) ? solids(subject) : lines(subject)).flatMap(([shape, target]) => [
                ...Array.cartesian(shape.rings, target.rings).flatMap(([ring, boundary]) => sweep(ring, boundary, target.closed)),
                ...(target.filled ? translateBy(target.rings, shape.rings, sign) : []),
                ...translateBy(scalePaths64(shape.rings, sign), target.rings, 1),
            ]);
            return Region.of(Path.fromPolygons(scalePathsD(union(swept, FillRule.NonZero), 1 / scale).map((ring) => ring.map(({ x, y }) => Point.of(x, y)))));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { minkowski };
