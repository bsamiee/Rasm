import { areaPaths, Clipper, minkowskiDiff, minkowskiSum, reversePaths, translatePaths, union } from 'clipper2-ts';
import { Array, Filter, Function, Number, Option, pipe, Schema, Struct, Tuple } from 'effect';
import { evalDeCasteljau } from 'flo-bezier3';
import { get2ndMomentOfInertia, getProdMomentOfInertia, getShapeArea, getShapeCentroid, translateShape } from 'flo-boolean';
import { contains, exclude, intersect, type RegionValues, split, subtract, unite } from 'paper/boolean';
import { offset } from 'paper/offset';
import { CurveKernel } from '#/kernels/curve';
import { PolygonKernel } from '#/kernels/polygon';
import { Path } from '#/path';
import type { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMBINE = {
    union: (region, others) => unite([region, ...others]),
    intersection: intersect,
    difference: subtract,
    xor: exclude,
} as const satisfies Record<string, (region: RegionValues, others: RegionValues[]) => RegionValues>;

const MINKOWSKI = {
    sum: { sweep: minkowskiSum, sign: 1 },
    difference: { sweep: minkowskiDiff, sign: -1 },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Operation = Schema.Literals(Struct.keys(COMBINE));

class Moments extends Schema.Opaque<Moments>()(
    Schema.Struct({
        area: Schema.Finite,
        centroid: Point,
        ixx: Schema.Finite,
        iyy: Schema.Finite,
        ixy: Schema.Finite,
        principalAxes: Schema.Struct({ eigenValues: Schema.Tuple([Schema.Finite, Schema.Finite]), eigenVectors: Schema.Tuple([Point, Point]) }),
    }),
) {}

class Region extends Schema.Class<Region, { readonly brand: unique symbol }>('Region')({
    path: Path,
    fillRule: Path.FillRule,
}) {
    // --- [SCHEMAS]

    static readonly Operation = Operation;
    static readonly Moments = Moments;

    // --- [CONSTRUCTORS]

    static readonly of = (path: Path, fillRule: typeof Path.FillRule.Type = 'nonzero'): Region => Region.make({ path: path.close(), fillRule });

    static readonly empty = Region.of(Path.empty);

    static readonly unionAll = (regions: Iterable<Region>): Region =>
        Array.match(Array.fromIterable(regions), {
            onEmpty: () => Region.empty,
            onNonEmpty: (all) => Region.empty.combine(all, 'union'),
        });

    // --- [RESOLUTION]

    resolve(): Region {
        return resolved(this);
    }
    components(): readonly Region[] {
        return pieces(this.resolve().path.contours);
    }

    // --- [MEASUREMENTS]

    bounds(): Option.Option<Box> {
        return this.resolve().path.bounds();
    }
    contains(point: Point): boolean {
        return contains(values(this), Point.toTuple(point));
    }
    covers(other: Region): boolean {
        return other.combine(this, 'difference').path.isEmpty;
    }
    area(): number {
        return Math.abs(this.resolve().path.signedArea());
    }
    moments(): Option.Option<Moments> {
        const curves = this.resolve().path.toBeziers().flat();
        return pipe(
            getShapeArea(curves),
            Option.liftPredicate((total) => total !== 0),
            Option.map((total) => {
                const centroid = getShapeCentroid(curves);
                const centered = translateShape(
                    centroid.map((coordinate) => -coordinate),
                    curves,
                );
                const [ixx = 0, iyy = 0] = get2ndMomentOfInertia(centered).map((moment) => Math.sign(total) * moment);
                const ixy = Math.sign(total) * getProdMomentOfInertia(centered);
                const mean = (ixx + iyy) / 2;
                const radius = Math.hypot((ixx - iyy) / 2, ixy);
                const axis = Point.polar(Math.atan2(2 * ixy, iyy - ixx) / 2, 1);
                return { area: Math.abs(total), centroid: Point.fromTuple(centroid), ixx, iyy, ixy, principalAxes: { eigenValues: Tuple.make(mean - radius, mean + radius), eigenVectors: Tuple.make(axis, Point.perpendicular(axis)) } };
            }),
        );
    }

    // --- [OPERATIONS]

    combine(others: Region | Array.NonEmptyReadonlyArray<Region>, operation: typeof Operation.Type): Region {
        return Region.of(Path.make({ contours: CurveKernel.contours(COMBINE[operation](values(this), Array.ensure(others).map(values)).paths) }));
    }
    split(other: Region): readonly Region[] {
        return [COMBINE.difference, COMBINE.intersection].flatMap((cut) => pieces(CurveKernel.contours(cut(values(this), [values(other)]).paths)));
    }
    offset(delta: number, join?: typeof Path.Join.Type): Region {
        return Region.of(Path.make({ contours: CurveKernel.contours(offset(values(this.resolve()), delta, CurveKernel.corner(join)).paths) }));
    }
    clip(path: Path): Path {
        return Path.make({ contours: CurveKernel.contours(split(CurveKernel.values(path.contours), values(this.resolve())).inside) });
    }
    minkowski(pattern: Region, { tolerance, operation = 'sum' }: { readonly tolerance: typeof Path.Tolerance.Type; readonly operation?: keyof typeof MINKOWSKI }): Region {
        const { sweep, sign } = MINKOWSKI[operation];
        const grid = PolygonKernel.grid([pattern.path, this.path]);
        const solids = (region: Region) =>
            region.components().flatMap((component) => {
                const traced = grid.rings(component.path, tolerance).closed;
                const rings = areaPaths(traced) < 0 ? reversePaths(traced) : traced;
                return Array.head(rings).pipe(
                    Option.flatMap(Array.head),
                    Option.map((anchor) => ({ rings, anchor })),
                    Option.toArray,
                );
            });
        return Region.of(
            grid.path(
                union(
                    Array.cartesian(solids(pattern), solids(this)).flatMap(([shape, target]) => [
                        ...Array.cartesian(shape.rings, target.rings).flatMap(([ring, boundary]) => sweep(ring, boundary, true)),
                        ...translatePaths(target.rings, sign * shape.anchor.x, sign * shape.anchor.y),
                        ...translatePaths(Clipper.scalePaths(shape.rings, sign), target.anchor.x, target.anchor.y),
                    ]),
                    PolygonKernel.fillRule.nonzero,
                ),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const values = Function.memoize((region: Region): RegionValues => ({ paths: CurveKernel.values(region.path.contours), fillRule: region.fillRule }));

const resolved = Function.memoizeIdempotent((region: Region) => Region.make({ path: Path.make({ contours: CurveKernel.contours(unite([values(region)]).paths) }), fillRule: region.fillRule }));

const pieces = (contours: Path['contours']): readonly Region[] => {
    const signed = contours.map((contour) => ({ contour, area: Path.make({ contours: [contour] }).signedArea() }));
    const orientation = Math.sign(Number.sumAll(signed.map(Struct.get('area'))));
    const [outers, inners] = Array.partition(
        signed,
        Filter.fromPredicate(({ area }) => Math.sign(area) === orientation),
    );
    const shells = Array.sortWith(outers, ({ area }) => Math.abs(area), Number.Order).map(({ contour }): { readonly contour: typeof contour; readonly region: RegionValues } => ({ contour, region: { paths: CurveKernel.values([contour]), fillRule: 'nonzero' } }));
    const holes = inners.map(({ contour }) => ({
        contour,
        owner: pipe(
            Array.head(
                Path.make({ contours: [contour] })
                    .toBeziers()
                    .flat(),
            ),
            Option.flatMap((curve) => Array.findFirstIndex(shells, ({ region }) => contains(region, evalDeCasteljau(curve, 0.5)))),
        ),
    }));
    return shells.map(({ contour }, index) => Region.of(Path.make({ contours: [contour, ...holes.filter(({ owner }) => Option.contains(owner, index)).map(Struct.get('contour'))] })));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
