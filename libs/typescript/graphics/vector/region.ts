import { Array, Function, Option, pipe, Schema, Struct, Tuple } from 'effect';
import { evalDeCasteljau } from 'flo-bezier3';
import { get2ndMomentOfInertia, getProdMomentOfInertia, getShapeArea, getShapeCentroid, getTurningNumber, translateShape } from 'flo-boolean';
import { contains, exclude, intersect, type RegionValues, split, subtract, unite } from 'paper/boolean';
import { offset } from 'paper/offset';
import { Path } from '#/path';
import type { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import type { Transform } from '#/primitives/transform';

// --- [VALUES] --------------------------------------------------------------------------

const COMBINE = { union: (region, others) => unite([region, ...others]), intersection: intersect, difference: subtract, xor: exclude } as const satisfies Record<string, (region: RegionValues, others: RegionValues[]) => RegionValues>;

// --- [TYPES] ---------------------------------------------------------------------------

class Region extends Schema.Class<Region, { readonly brand: unique symbol }>('Region')({ path: Path, fillRule: Path.FillRule }) {
    static readonly Operation = Schema.Literals(Struct.keys(COMBINE));
    static readonly Moments = Schema.Struct({ area: Schema.Finite, centroid: Point, ixx: Schema.Finite, iyy: Schema.Finite, ixy: Schema.Finite, principalAxes: Schema.Struct({ eigenvalues: Schema.Tuple([Schema.Finite, Schema.Finite]), eigenvectors: Schema.Tuple([Point, Point]) }) });

    static readonly of = (path: Path, fillRule: typeof Path.FillRule.Type = 'nonzero'): Region => Region.make({ path: path.close(), fillRule });
    static readonly empty = Region.of(Path.empty);
    static readonly unionAll = (regions: Iterable<Region>): Region => Array.match(Array.fromIterable(regions), { onEmpty: () => Region.empty, onNonEmpty: (all) => Region.empty.combine(all, 'union') });

    // --- [RESOLUTION]

    resolve(): Region {
        return resolveCrossings(this);
    }

    components(): readonly Region[] {
        return componentsOf(this);
    }

    // --- [QUERIES]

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

    turning(): readonly number[] {
        return this.path.toBeziers().map((loop) => getTurningNumber(loop));
    }

    moments(): Option.Option<typeof Region.Moments.Type> {
        const curves = this.resolve().path.toBeziers().flat();
        return pipe(
            getShapeArea(curves),
            Option.liftPredicate((total) => total !== 0),
            Option.map((total) => {
                const centroid = getShapeCentroid(curves);
                const centeredCurves = translateShape(
                    centroid.map((coordinate) => -coordinate),
                    curves,
                );
                const [ixx = 0, iyy = 0] = get2ndMomentOfInertia(centeredCurves).map((moment) => Math.sign(total) * moment);
                const ixy = Math.sign(total) * getProdMomentOfInertia(centeredCurves);
                const mean = (ixx + iyy) / 2;
                const radius = Math.hypot((ixx - iyy) / 2, ixy);
                const axis = Point.polar(Math.atan2(2 * ixy, iyy - ixx) / 2, 1);
                return { area: Math.abs(total), centroid: Point.fromTuple(centroid), ixx, iyy, ixy, principalAxes: { eigenvalues: Tuple.make(mean - radius, mean + radius), eigenvectors: Tuple.make(axis, Point.perpendicular(axis)) } };
            }),
        );
    }

    // --- [TRANSFORMS]

    transform(matrix: Transform): Region {
        return Region.make({ path: this.path.transform(matrix), fillRule: this.fillRule });
    }

    combine(others: Region | Array.NonEmptyReadonlyArray<Region>, operation: typeof Region.Operation.Type): Region {
        return Region.of(Path.fromHandles(COMBINE[operation](values(this), Array.ensure(others).map(values)).paths));
    }

    split(other: Region): readonly Region[] {
        return [COMBINE.difference, COMBINE.intersection].flatMap((operation) => nestContours(Path.fromHandles(operation(values(this), [values(other)]).paths)));
    }

    offset(delta: number, join?: typeof Path.Join.Type): Region {
        return Region.of(Path.fromHandles(offset(values(this.resolve()), delta, join && Path.Join.options(join)).paths));
    }

    clip(path: Path, side: 'inside' | 'outside' = 'inside'): Path {
        return Path.fromHandles(split(path.toHandles(), values(this.resolve()))[side]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const values = Function.memoize((region: Region): RegionValues => ({ paths: region.path.toHandles(), fillRule: region.fillRule }));
const componentsOf = Function.memoize((region: Region): readonly Region[] => nestContours(Path.fromHandles(unite([values(region)]).paths)));
const resolveCrossings = Function.memoizeIdempotent((region: Region) => Region.make({ path: Path.concat(...componentsOf(region).map(Struct.get('path'))), fillRule: region.fillRule }));

const nestContours = (path: Path): readonly Region[] => {
    const loops = path.contours.map((contour) => {
        const loop = Path.make({ contours: [contour] });
        const [[edge = []] = []] = loop.toBeziers();
        return { loop, area: loop.signedArea(), box: Option.getOrThrow(loop.bounds()), region: { paths: loop.toHandles(), fillRule: 'nonzero' as const }, sample: evalDeCasteljau(edge, 0.5) };
    });
    const containers = new Map(loops.map((inner) => [inner, loops.filter((outer) => outer !== inner && outer.box.containsBox(inner.box) && contains(outer.region, inner.sample))]));
    const depth = (loop: (typeof loops)[number]) => containers.get(loop)?.length ?? 0;
    const withWinding = ({ loop, area }: (typeof loops)[number], sign: number) => (Math.sign(area) === sign ? loop : loop.reverse());
    return loops.filter((loop) => depth(loop) % 2 === 0).map((shell) => Region.of(Path.concat(withWinding(shell, 1), ...loops.filter((hole) => depth(hole) === depth(shell) + 1 && containers.get(hole)?.includes(shell)).map((hole) => withWinding(hole, -1)))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
