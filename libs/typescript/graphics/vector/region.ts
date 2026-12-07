import { booleanOpD, ClipType, EndType, FillRule, inflatePathsD, JoinType, minkowskiSumD, rectClipD, rectClipLinesD } from 'clipper2-ts';
import { Array, Function, Number, Option, Struct, Tuple } from 'effect';
import { maxAbsCoordinate, rotate90 } from 'flo-bezier3';
import { get2ndMomentOfInertia, getCentroidOfWeightedPoints, getProdMomentOfInertia, getShapeArea, getShapeCentroid, isLoopInLoop, reverseShapeOrientation, type SimplifyOptions, simplifyPaths } from 'flo-boolean';
import type { Box } from '#/box';
import { Path } from '#/path';
import { Point } from '#/point';
import { polygons } from '#/polygons';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rotated = (loops: number[][][][], quarterTurns: number): number[][][][] =>
    quarterTurns > 0
        ? rotated(
              loops.map((loop) => loop.map(rotate90)),
              quarterTurns - 1,
          )
        : loops;

const simplifyGroups = (loops: number[][][][], options?: SimplifyOptions): number[][][][][] =>
    loops.flat().some((curve) => maxAbsCoordinate(curve) > 0)
        ? Option.getOrElse(Option.firstSomeOf(Iterator.from([0, 1, 3, 2]).map((quarterTurns) => Option.map(Option.liftThrowable(simplifyPaths)(rotated(loops, quarterTurns), options), (groups) => groups.map((group) => rotated(group.map(Struct.get('beziers')), (4 - quarterTurns) % 4))))), Array.empty)
        : [];

// --- [COMPOSITION] ---------------------------------------------------------------------

const Region = {
    simplify: (path: Path, options?: SimplifyOptions): Path => Path.fromBeziers(simplifyGroups(path.toBeziers(true), options).flat()),
    combineCurves: (subject: Path, clip: Path, { operation, ...options }: Pick<SimplifyOptions, 'minLoopArea'> & { readonly operation: Exclude<ClipType, ClipType.NoClip> }): Path => {
        const { booleanOp, orientClip } = (
            {
                [ClipType.Union]: { booleanOp: 'OR', orientClip: reverseShapeOrientation },
                [ClipType.Intersection]: { booleanOp: 'AND', orientClip: reverseShapeOrientation },
                [ClipType.Difference]: { booleanOp: 'OR', orientClip: Function.identity },
                [ClipType.Xor]: { booleanOp: 'XOR', orientClip: reverseShapeOrientation },
            } satisfies Record<Exclude<ClipType, ClipType.NoClip>, Pick<SimplifyOptions, 'booleanOp'> & { readonly orientClip: (loop: number[][][]) => number[][][] }>
        )[operation];
        return Path.fromBeziers(
            simplifyGroups(
                [Tuple.make(subject, reverseShapeOrientation), Tuple.make(clip, orientClip)].flatMap(([path, orient]) => simplifyGroups(path.toBeziers(true), { forceOrientationNegative: true }).flat().map(orient)),
                { ...options, booleanOp },
            )
                .filter(([outer]) => outer !== undefined && getShapeArea(outer) > 0)
                .flat(),
        );
    },
    combine: (subject: Path, clip: Path, { operation, fillRule = FillRule.NonZero, ...options }: { readonly operation: ClipType; readonly fillRule?: FillRule; readonly tolerance?: number; readonly precision?: number }): Path => {
        const { precision, rings } = polygons([subject, clip], options);
        return Path.fromPolygons(booleanOpD(operation, rings(subject).closed, rings(clip).closed, fillRule, precision));
    },
    offset: (path: Path, delta: number, { join = JoinType.Miter, miterLimit, arcTolerance, ...options }: { readonly join?: JoinType; readonly miterLimit?: number; readonly tolerance?: number; readonly precision?: number; readonly arcTolerance?: number } = {}): Path => {
        const { precision, rings } = polygons([path], { ...options, pad: Math.abs(delta), minFeature: Math.abs(delta) });
        return Path.fromPolygons(inflatePathsD(rings(path).closed, delta, join, EndType.Polygon, miterLimit, precision, arcTolerance));
    },
    minkowski: (pattern: Path, path: Path, { operation = minkowskiSumD, closed = true, ...options }: { readonly operation?: typeof minkowskiSumD; readonly closed?: boolean; readonly tolerance?: number; readonly precision?: number } = {}): Path => {
        const { precision, rings } = polygons([pattern, path], options);
        const targets = rings(path, closed ? 3 : 2);
        return Path.fromPolygons(
            booleanOpD(
                ClipType.Union,
                Array.cartesian(rings(pattern).closed, closed ? targets.closed : [...targets.closed, ...targets.open]).flatMap(([ring, target]) => operation(ring, target, closed, precision)),
                null,
                FillRule.NonZero,
                precision,
            ),
        );
    },
    clipRect: (path: Path, rect: Box, options?: { readonly tolerance?: number; readonly precision?: number }): Path => {
        const { precision, rings } = polygons([path], { ...options, extraBox: rect });
        const { closed, open } = rings(path);
        const bounds = { left: rect.minX, top: rect.minY, right: rect.maxX, bottom: rect.maxY };
        return Path.concat(Path.fromPolygons(rectClipD(bounds, closed, precision)), Path.fromPolygons(rectClipLinesD(bounds, open, precision), false));
    },
    moments: (path: Path) => {
        const loops = path
            .toBeziers(true)
            .map((loop) => ({ loop, area: getShapeArea(loop) }))
            .filter(({ area }) => Math.abs(area) > 0 && Number.Number.isFinite(area));
        return Option.liftPredicate(Math.sumPrecise(loops.map(Struct.get('area'))), (total) => total !== 0 && Number.Number.isFinite(total)).pipe(
            Option.map((total) => {
                const secondMoments = loops.map(({ loop }) => get2ndMomentOfInertia(loop));
                const ixx = Math.sign(total) * Math.sumPrecise(secondMoments.map(([x = 0]) => x));
                const iyy = Math.sign(total) * Math.sumPrecise(secondMoments.map(([, y = 0]) => y));
                const ixy = Math.sign(total) * Math.sumPrecise(loops.map(({ loop }) => getProdMomentOfInertia(loop)));
                const radius = Math.hypot((ixx - iyy) / 2, ixy);
                const angle = Math.atan2(2 * ixy, iyy - ixx) / 2;
                return {
                    area: Math.abs(total),
                    centroid: Point.fromTuple(
                        getCentroidOfWeightedPoints(
                            loops.map(({ loop }) => getShapeCentroid(loop)),
                            loops.map(Struct.get('area')),
                        ),
                    ),
                    ixx,
                    iyy,
                    ixy,
                    principalAxes: { eigenValues: Tuple.make((ixx + iyy) / 2 - radius, (ixx + iyy) / 2 + radius), eigenVectors: Tuple.make(Point.of(Math.cos(angle), Math.sin(angle)), Point.of(-Math.sin(angle) + 0, Math.cos(angle))) },
                };
            }),
        );
    },
    containsLoop: (inner: Path, outer: Path): boolean => {
        const innerLoops = inner.toBeziers(true);
        const outerLoops = outer.toBeziers(true);
        const reach = Number.ReducerMax.combineAll([0, ...[...innerLoops, ...outerLoops].flat().map((curve) => maxAbsCoordinate(curve))]);
        const expMax = Math.ceil(Math.log2(reach));
        const containers = (loop: number[][][], loops: readonly number[][][][]) => loops.filter((candidate) => isLoopInLoop(expMax, loop, candidate)).length;
        return innerLoops.length > 0 && outerLoops.length > 0 && reach > 0 && Path.fromBeziers(innerLoops).intersections(Path.fromBeziers(outerLoops)).length === 0 && innerLoops.every((loop) => containers(loop, outerLoops) % 2 === 1) && outerLoops.every((loop) => containers(loop, innerLoops) % 2 === 0);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
