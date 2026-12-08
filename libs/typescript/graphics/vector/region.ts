import { minkowskiDiff, minkowskiSum, union } from 'clipper2-ts';
import { Array, Option, Schema, Struct, Tuple } from 'effect';
import { get2ndMomentOfInertia, getProdMomentOfInertia, getShapeArea, getShapeCentroid, translateShape } from 'flo-boolean';
import type { Box } from '#/box';
import { CurveKernel } from '#/kernels/curve';
import { PolygonKernel } from '#/kernels/polygon';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMBINE = {
    union: (subject, clip) => subject.unite(clip, { insert: false }),
    intersection: (subject, clip) => subject.intersect(clip, { insert: false }),
    difference: (subject, clip) => subject.subtract(clip, { insert: false }),
    xor: (subject, clip) => subject.exclude(clip, { insert: false }),
} as const satisfies Record<string, (subject: ReturnType<typeof CurveKernel.item>, clip: ReturnType<typeof CurveKernel.item>) => Parameters<typeof CurveKernel.contours>[0]>;

const MINKOWSKI = { sum: minkowskiSum, difference: minkowskiDiff } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Operation = Schema.Literals(Struct.keys(COMBINE));

class Region extends Schema.Class<Region, { readonly brand: unique symbol }>('Region')({
    path: Path,
    fillRule: Path.FillRule,
}) {
    // --- [SCHEMAS]

    static readonly Operation = Operation;

    // --- [CONSTRUCTORS]

    static readonly of = (path: Path, fillRule: typeof Path.FillRule.Type = 'nonzero'): Region => Region.make({ path: path.closed(), fillRule });

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        return this.path.bounds();
    }
    contains(point: Point): boolean {
        return CurveKernel.item(this.path.contours, this.fillRule).contains(point);
    }
    covers(other: Region): boolean {
        return other.combine(this, 'difference').path.isEmpty;
    }
    area(): number {
        return Math.abs(this.combine(this, 'union').path.signedArea());
    }
    moments() {
        const curves = this.combine(this, 'union').path.toBeziers().flat();
        return Option.liftPredicate(getShapeArea(curves), (total) => total !== 0 && Number.isFinite(total)).pipe(
            Option.map((total) => {
                const centroid = getShapeCentroid(curves);
                const centered = translateShape(
                    centroid.map((coordinate) => -coordinate),
                    curves,
                );
                const [ixx = 0, iyy = 0] = get2ndMomentOfInertia(centered).map((moment) => Math.sign(total) * moment);
                const ixy = Math.sign(total) * getProdMomentOfInertia(centered);
                const radius = Math.hypot((ixx - iyy) / 2, ixy);
                const angle = Math.atan2(2 * ixy, iyy - ixx) / 2;
                return {
                    area: Math.abs(total),
                    centroid: Point.fromTuple(centroid),
                    ixx,
                    iyy,
                    ixy,
                    principalAxes: { eigenValues: Tuple.make((ixx + iyy) / 2 - radius, (ixx + iyy) / 2 + radius), eigenVectors: Tuple.make(Point.of(Math.cos(angle), Math.sin(angle)), Point.of(-Math.sin(angle), Math.cos(angle))) },
                };
            }),
        );
    }

    // --- [OPERATIONS]

    combine(other: Region, operation: typeof Operation.Type): Region {
        return Region.of(Path.make({ contours: CurveKernel.contours(COMBINE[operation](CurveKernel.item(this.path.contours, this.fillRule), CurveKernel.item(other.path.contours, other.fillRule))) }));
    }
    offset(delta: number, join?: typeof Path.Join.Type): Region {
        return Region.of(Path.make({ contours: CurveKernel.contours(CurveKernel.item(this.path.contours, this.fillRule).offset(delta, { ...CurveKernel.corner(join), insert: false })) }));
    }
    clip(path: Path): Path {
        return Path.make({ contours: CurveKernel.contours(CurveKernel.item(path.contours).intersect(CurveKernel.item(this.path.contours, this.fillRule), { insert: false, trace: false })) });
    }
    minkowski(pattern: Region, { tolerance, operation = 'sum' }: { readonly tolerance: typeof Path.Tolerance.Type; readonly operation?: keyof typeof MINKOWSKI }): Region {
        const grid = PolygonKernel.grid([pattern.path, this.path]);
        return Region.of(
            grid.path(
                union(
                    Array.cartesian(grid.rings(pattern.path, tolerance).closed, grid.rings(this.path, tolerance).closed).flatMap(([ring, target]) => MINKOWSKI[operation](ring, target, true)),
                    PolygonKernel.fillRule.nonzero,
                ),
            ),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
