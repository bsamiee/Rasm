import { booleanOpD, ClipType, EndType, inflatePathsD, minkowskiDiffD, minkowskiSumD, type PathD, type PathsD, rectClipD, rectClipLinesD } from 'clipper2-ts';
import { Array, Match, Number, Option, Result, Schema, Struct } from 'effect';
import { maxAbsCoordinate, rotate90, rotateNeg90 } from 'flo-bezier3';
import { get2ndMomentOfInertia, getCentroidOfWeightedPoints, getProdMomentOfInertia, getShapeArea, getShapeCentroid, isLoopInLoop, reverseShapeOrientation, type SimplifyOptions, simplifyPaths } from 'flo-boolean';
import type { Box } from '#/box';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [TYPES] ---------------------------------------------------------------------------

type Operation = 'union' | 'intersection' | 'difference' | 'xor';
type FillRule = 'evenodd' | 'nonzero' | 'positive' | 'negative';
type Join = 'miter' | 'square' | 'bevel' | 'round';
type MinkowskiOperation = 'sum' | 'difference';
type CurveTransform = (curve: number[][]) => number[][];

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPERATIONS: Record<Operation, { readonly clipper: ClipType; readonly flo?: 'OR' | 'AND' | 'XOR' }> = {
    union: { clipper: ClipType.Union, flo: 'OR' },
    intersection: { clipper: ClipType.Intersection, flo: 'AND' },
    difference: { clipper: ClipType.Difference },
    xor: { clipper: ClipType.Xor, flo: 'XOR' },
};

const MINKOWSKI_OPERATIONS: Record<MinkowskiOperation, (pattern: PathD, path: PathD, isClosed: boolean, decimalPlaces?: number) => PathsD> = { sum: minkowskiSumD, difference: minkowskiDiffD };

const rotate180: CurveTransform = (curve) => rotate90(rotate90(curve));
const LOSSLESS_ROTATIONS: readonly { readonly forward: CurveTransform; readonly inverse: CurveTransform }[] = [
    { forward: (curve) => curve, inverse: (curve) => curve },
    { forward: rotate90, inverse: rotateNeg90 },
    { forward: rotateNeg90, inverse: rotate90 },
    { forward: rotate180, inverse: rotate180 },
];

// --- [MODELS] --------------------------------------------------------------------------

const Operation = Schema.Literals(Struct.keys(OPERATIONS));
const FillRule = Schema.Literals(Struct.keys(Clipper.fillRules));
const Join = Schema.Literals(Struct.keys(Clipper.joinTypes));
const MinkowskiOperation = Schema.Literals(Struct.keys(MINKOWSKI_OPERATIONS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const maxLoopCoordinate = (loops: readonly number[][][][]): number => loops.flat().reduce((max, curve) => Math.max(max, maxAbsCoordinate(curve)), 0);

const transformLoops = (loops: readonly number[][][][], mapCurve: CurveTransform): number[][][][] => loops.map((loop) => loop.map(mapCurve));

const simplifyGroups = (loops: number[][][][], options?: SimplifyOptions): number[][][][][] =>
    loops.length === 0 || maxLoopCoordinate(loops) === 0
        ? []
        : Option.getOrElse(Option.firstSomeOf(Iterator.from(LOSSLESS_ROTATIONS).map(({ forward, inverse }) => Option.liftThrowable(() => simplifyPaths(transformLoops(loops, forward), options).map((group) => transformLoops(group.map(Struct.get('beziers')), inverse)))())), Array.empty<number[][][][]>);

const normalizeNegative = (loops: number[][][][]): number[][][][] => simplifyGroups(loops, { forceOrientationNegative: true }).flat();

const normalizePositive = (loops: number[][][][]): number[][][][] => normalizeNegative(loops).map(reverseShapeOrientation);

const differenceCurves = (loopsA: number[][][][], loopsB: number[][][][], options?: Pick<SimplifyOptions, 'minLoopArea'>): Path =>
    Match.value({ emptyA: loopsA.length === 0 || maxLoopCoordinate(loopsA) === 0, emptyB: loopsB.length === 0 || maxLoopCoordinate(loopsB) === 0 }).pipe(
        Match.when({ emptyA: true }, () => Path.empty),
        Match.when({ emptyB: true }, () => Path.fromBeziers(simplifyGroups(loopsA, options).flat(), true)),
        Match.orElse(() =>
            Path.fromBeziers(
                simplifyGroups([...normalizePositive(loopsA), ...normalizeNegative(loopsB)], options)
                    .filter(([outer]) => outer !== undefined && getShapeArea(outer) > 0)
                    .flat(),
                true,
            ),
        ),
    );

const principalAxesOf = (ixx: number, iyy: number, ixy: number) => {
    const avg = (ixx + iyy) / 2;
    const radius = Math.hypot((ixx - iyy) / 2, ixy);
    const angle = Math.atan2(2 * ixy, iyy - ixx) / 2;
    const cos = Math.cos(angle);
    const sin = Math.sin(angle);
    return { eigenValues: [avg - radius, avg + radius] as const, eigenVectors: [Point.of(cos, sin), Point.of(-sin + 0, cos)] as const };
};

const containingCount = (expMax: number, target: number[][][], loops: readonly number[][][][]): number => loops.filter((loop) => isLoopInLoop(expMax, target, loop)).length;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Region = {
    Operation,
    FillRule,
    Join,
    MinkowskiOperation,
    simplify: (path: Path, options?: { readonly forceOrientationNegative?: boolean }): Path => Path.fromBeziers(simplifyGroups(path.toBeziers(true), options).flat(), true),
    combineCurves: (operation: Operation, subject: Path, clip: Path, options?: Pick<SimplifyOptions, 'minLoopArea'>): Path => {
        const loopsA = subject.toBeziers(true);
        const loopsB = clip.toBeziers(true);
        return Match.value(operation).pipe(
            Match.when('difference', () => differenceCurves(loopsA, loopsB, options)),
            Match.when('intersection', () => (loopsA.length === 0 || loopsB.length === 0 ? Path.empty : Path.fromBeziers(simplifyGroups([...normalizePositive(loopsA), ...normalizePositive(loopsB)], { ...options, booleanOp: 'AND' }).flat(), true))),
            Match.orElse((kind) => Path.fromBeziers(simplifyGroups([...normalizePositive(loopsA), ...normalizePositive(loopsB)], { ...options, booleanOp: OPERATIONS[kind].flo ?? 'OR' }).flat(), true)),
        );
    },
    combine: (operation: Operation, subject: Path, clip: Path, options?: { readonly fillRule?: FillRule; readonly tolerance?: number; readonly precision?: number }): Path => {
        const metrics = Clipper.adaptiveMetrics([subject, clip]);
        const tolerance = options?.tolerance ?? metrics.tolerance;
        const subjectPolygons = Clipper.toPaths(subject, tolerance, true);
        const clipPolygons = Clipper.toPaths(clip, tolerance, true);
        return subjectPolygons.length === 0 && clipPolygons.length === 0 ? Path.empty : Clipper.fromPaths(booleanOpD(OPERATIONS[operation].clipper, subjectPolygons, clipPolygons, Clipper.fillRules[options?.fillRule ?? 'nonzero'], options?.precision ?? metrics.precision), true);
    },
    offset: (path: Path, delta: number, options?: { readonly join?: Join; readonly miterLimit?: number; readonly tolerance?: number; readonly precision?: number; readonly arcTolerance?: number }): Path => {
        const metrics = Clipper.adaptiveMetrics([path], { pad: Math.abs(delta), minFeature: Math.abs(delta) });
        const polygons = Clipper.toPaths(path, options?.tolerance ?? metrics.tolerance, true);
        return polygons.length === 0 ? Path.empty : Clipper.fromPaths(inflatePathsD(polygons, delta, Clipper.joinTypes[options?.join ?? 'miter'], EndType.Polygon, options?.miterLimit, Number.clamp(options?.precision ?? metrics.precision, { minimum: -8, maximum: 8 }), options?.arcTolerance), true);
    },
    minkowski: (operation: MinkowskiOperation, pattern: Path, path: Path, options?: { readonly closed?: boolean; readonly tolerance?: number; readonly precision?: number }): Path => {
        const metrics = Clipper.adaptiveMetrics([pattern, path]);
        const tolerance = options?.tolerance ?? metrics.tolerance;
        const precision = Number.clamp(options?.precision ?? metrics.precision, { minimum: -8, maximum: 8 });
        const closed = options?.closed ?? true;
        const combined = Array.cartesian(Clipper.toPaths(pattern, tolerance, true), Clipper.toPaths(path, tolerance, closed)).flatMap(([pat, target]) => MINKOWSKI_OPERATIONS[operation](pat, target, closed, precision));
        return combined.length === 0 ? Path.empty : Clipper.fromPaths(booleanOpD(ClipType.Union, combined, null, Clipper.fillRules.nonzero, precision), true);
    },
    clipRect: (path: Path, rect: Box, options?: { readonly tolerance?: number; readonly precision?: number }): Path => {
        const metrics = Clipper.adaptiveMetrics([path], { extraBox: rect });
        const precision = Number.clamp(options?.precision ?? metrics.precision, { minimum: -8, maximum: 8 });
        const clipBox = { left: rect.minX, top: rect.minY, right: rect.maxX, bottom: rect.maxY };
        const { closed, open } = Clipper.partitionPaths(path, options?.tolerance ?? metrics.tolerance);
        return Path.concat(closed.length === 0 ? Path.empty : Clipper.fromPaths(rectClipD(clipBox, closed, precision), true), open.length === 0 ? Path.empty : Clipper.fromPaths(rectClipLinesD(clipBox, open, precision), false));
    },
    moments: (path: Path) => {
        const entries = Array.filterMap(path.toBeziers(true), (loop) => {
            const area = getShapeArea(loop);
            return Math.abs(area) > 0 && Number.Number.isFinite(area) ? Result.succeed({ loop, area }) : Result.failVoid;
        });
        return Option.liftPredicate(Math.sumPrecise(entries.map(Struct.get('area'))), (area) => area !== 0 && Number.Number.isFinite(area)).pipe(
            Option.map((signedTotal) => {
                const sign = signedTotal < 0 ? -1 : 1;
                const loops = entries.map(Struct.get('loop'));
                const secondMoments = loops.map(get2ndMomentOfInertia);
                const ixx = sign * Math.sumPrecise(secondMoments.map(([x = 0]) => x));
                const iyy = sign * Math.sumPrecise(secondMoments.map(([, y = 0]) => y));
                const ixy = sign * Math.sumPrecise(loops.map(getProdMomentOfInertia));
                return {
                    area: signedTotal * sign,
                    centroid: Point.fromTuple(getCentroidOfWeightedPoints(loops.map(getShapeCentroid), entries.map(Struct.get('area')))),
                    ixx,
                    iyy,
                    ixy,
                    principalAxes: principalAxesOf(ixx, iyy, ixy),
                };
            }),
        );
    },
    containsLoop: (inner: Path, outer: Path): boolean => {
        const innerLoops = inner.toBeziers(true);
        const outerLoops = outer.toBeziers(true);
        const maxCoordinate = maxLoopCoordinate([...innerLoops, ...outerLoops]);
        const expMax = maxCoordinate > 0 ? Math.ceil(Math.log2(maxCoordinate)) : 0;
        return (
            innerLoops.length > 0 &&
            outerLoops.length > 0 &&
            maxCoordinate > 0 &&
            Path.intersections(Path.fromBeziers(innerLoops, true), Path.fromBeziers(outerLoops, true)).length === 0 &&
            innerLoops.every((loop) => containingCount(expMax, loop, outerLoops) % 2 === 1) &&
            outerLoops.every((loop) => containingCount(expMax, loop, innerLoops) % 2 === 0)
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
