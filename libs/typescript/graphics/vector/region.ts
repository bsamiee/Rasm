import { booleanOpD, ClipType, EndType, inflatePathsD, minkowskiDiffD, minkowskiSumD, rectClipD, rectClipLinesD } from 'clipper2-ts';
import { Array, Match, Option, Schema, Struct } from 'effect';
import { maxAbsCoordinate } from 'flo-bezier3';
import * as FloBoolean from 'flo-boolean';
import type { Box } from '#/box';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [TYPES] ---------------------------------------------------------------------------

type Operation = typeof Operation.Type;
type FillRule = typeof FillRule.Type;
type Join = typeof Join.Type;
type MinkowskiOperation = typeof MinkowskiOperation.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPERATIONS = {
    union: { clipper: ClipType.Union, flo: 'OR' },
    intersection: { clipper: ClipType.Intersection, flo: 'AND' },
    difference: { clipper: ClipType.Difference },
    xor: { clipper: ClipType.Xor, flo: 'XOR' },
} as const;

const MINKOWSKI_OPERATIONS = {
    sum: minkowskiSumD,
    difference: minkowskiDiffD,
} as const;

const Operation = Schema.Literals(Struct.keys(OPERATIONS));
const FillRule = Schema.Literals(Struct.keys(Clipper.fillRules));
const Join = Schema.Literals(Struct.keys(Clipper.joinTypes));
const MinkowskiOperation = Schema.Literals(Struct.keys(MINKOWSKI_OPERATIONS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const maxLoopCoordinate = (loops: readonly number[][][][]): number => loops.flat().reduce((max, curve) => Math.max(max, maxAbsCoordinate(curve)), 0);

const normalizeNegative = (loops: number[][][][]): number[][][][] => (loops.length === 0 || maxLoopCoordinate(loops) === 0 ? [] : FloBoolean.simplifyPaths(loops, { forceOrientationNegative: true }).flat().map(Struct.get('beziers')));

const normalizePositive = (loops: number[][][][]): number[][][][] => normalizeNegative(loops).map(FloBoolean.reverseShapeOrientation);

const runFloBoolean = (operation: 'AND' | 'OR' | 'XOR', loops: number[][][][], options?: Pick<FloBoolean.SimplifyOptions, 'minLoopArea'>): Path => (loops.length === 0 || maxLoopCoordinate(loops) === 0 ? Path.empty : Path.fromBeziers(FloBoolean.boolean(operation, loops, options), true));

const differenceCurves = (subject: Path, loopsA: number[][][][], loopsB: number[][][][], options?: Pick<FloBoolean.SimplifyOptions, 'minLoopArea'>): Path => {
    const positiveA = loopsA.length === 0 || loopsB.length === 0 ? [] : normalizePositive(loopsA);
    return Match.value({ emptyA: loopsA.length === 0, emptyB: loopsB.length === 0 }).pipe(
        Match.when({ emptyA: true }, () => Path.empty),
        Match.when({ emptyB: true }, () => subject),
        Match.orElse(() => runFloBoolean('AND', [...positiveA, ...positiveA, ...normalizeNegative(loopsB)], options)),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Region = {
    Operation,
    FillRule,
    Join,
    MinkowskiOperation,
    simplify: (path: Path, options?: { readonly forceOrientationNegative?: boolean }): Path => {
        const loops = path.toBeziers(true);
        return loops.length === 0 || maxLoopCoordinate(loops) === 0
            ? Path.empty
            : Path.fromBeziers(
                  FloBoolean.simplifyPaths(loops, options).flatMap((group) => group.map(Struct.get('beziers'))),
                  true,
              );
    },
    combineCurves: (operation: Operation, subject: Path, clip: Path, options?: Pick<FloBoolean.SimplifyOptions, 'minLoopArea'>): Path => {
        const loopsA = subject.toBeziers(true);
        const loopsB = clip.toBeziers(true);
        return Match.value(operation).pipe(
            Match.when('difference', () => differenceCurves(subject, loopsA, loopsB, options)),
            Match.when('intersection', () => (loopsA.length === 0 || loopsB.length === 0 ? Path.empty : runFloBoolean('AND', [...normalizePositive(loopsA), ...normalizePositive(loopsB)], options))),
            Match.orElse((kind) => runFloBoolean(OPERATIONS[kind].flo, [...normalizePositive(loopsA), ...normalizePositive(loopsB)], options)),
        );
    },
    combine: (
        operation: Operation,
        subject: Path,
        clip: Path,
        options?: {
            readonly fillRule?: FillRule;
            readonly tolerance?: number;
            readonly precision?: number;
        },
    ): Path => {
        const metrics = Clipper.adaptiveMetrics([subject, clip]);
        const tolerance = options?.tolerance ?? metrics.tolerance;
        const subjectPolygons = Clipper.toPaths(subject, tolerance, true);
        const clipPolygons = Clipper.toPaths(clip, tolerance, true);
        return subjectPolygons.length === 0 && clipPolygons.length === 0 ? Path.empty : Clipper.fromPaths(booleanOpD(OPERATIONS[operation].clipper, subjectPolygons, clipPolygons, Clipper.fillRules[options?.fillRule ?? 'nonzero'], options?.precision ?? metrics.precision), true);
    },
    offset: (
        path: Path,
        delta: number,
        options?: {
            readonly join?: Join;
            readonly miterLimit?: number;
            readonly tolerance?: number;
            readonly precision?: number;
            readonly arcTolerance?: number;
        },
    ): Path => {
        const metrics = Clipper.adaptiveMetrics([path]);
        const polygons = Clipper.toPaths(path, options?.tolerance ?? metrics.tolerance, true);
        return polygons.length === 0 ? Path.empty : Clipper.fromPaths(inflatePathsD(polygons, delta, Clipper.joinTypes[options?.join ?? 'miter'], EndType.Polygon, options?.miterLimit, options?.precision ?? metrics.precision, options?.arcTolerance), true);
    },
    minkowski: (
        operation: MinkowskiOperation,
        pattern: Path,
        path: Path,
        options?: {
            readonly closed?: boolean;
            readonly tolerance?: number;
            readonly precision?: number;
        },
    ): Path => {
        const metrics = Clipper.adaptiveMetrics([pattern, path]);
        const tolerance = options?.tolerance ?? metrics.tolerance;
        const closed = options?.closed ?? true;
        const [patternPolygon] = Clipper.toPaths(pattern, tolerance, true);
        const [targetPolygon] = Clipper.toPaths(path, tolerance, closed);
        return patternPolygon === undefined || targetPolygon === undefined ? Path.empty : Clipper.fromPaths(MINKOWSKI_OPERATIONS[operation](patternPolygon, targetPolygon, closed, options?.precision ?? metrics.precision), true);
    },
    clipRect: (
        path: Path,
        rect: Box,
        options?: {
            readonly tolerance?: number;
            readonly precision?: number;
        },
    ): Path => {
        const metrics = Clipper.adaptiveMetrics([path], { extraBox: rect });
        const precision = options?.precision ?? metrics.precision;
        const clipBox = { left: rect.minX, top: rect.minY, right: rect.maxX, bottom: rect.maxY };
        const { closed, open } = Clipper.partitionPaths(path, options?.tolerance ?? metrics.tolerance);
        const clippedClosed = closed.length === 0 ? Path.empty : Clipper.fromPaths(rectClipD(clipBox, closed, precision), true);
        const clippedOpen = open.length === 0 ? Path.empty : Clipper.fromPaths(rectClipLinesD(clipBox, open, precision), false);
        return Path.concat(clippedClosed, clippedOpen);
    },
    moments: (
        path: Path,
    ): Option.Option<{
        readonly area: number;
        readonly centroid: Point;
        readonly ixx: number;
        readonly iyy: number;
        readonly ixy: number;
        readonly principalAxes: {
            readonly eigenValues: readonly [number, number];
            readonly eigenVectors: readonly [Point, Point];
        };
    }> =>
        Option.liftPredicate(path.toBeziers(true), (loops): loops is Array.NonEmptyArray<number[][][]> => Array.isArrayNonEmpty(loops) && maxLoopCoordinate(loops) > 0).pipe(
            Option.flatMap((loops) => {
                const areas = loops.map(FloBoolean.getShapeArea);
                const totalArea = Math.sumPrecise(areas);
                return Option.liftPredicate(totalArea, (area) => area !== 0 && Number.isFinite(area)).pipe(
                    Option.map((area) => {
                        const secondMoments = loops.map(FloBoolean.get2ndMomentOfInertia);
                        const axes = FloBoolean.getPrincipalAxes(Array.headNonEmpty(loops));
                        return {
                            area,
                            centroid: Point.fromTuple(FloBoolean.getCentroidOfWeightedPoints(loops.map(FloBoolean.getShapeCentroid), areas)),
                            ixx: Math.sumPrecise(secondMoments.map(([ixx = 0]) => ixx)),
                            iyy: Math.sumPrecise(secondMoments.map(([, iyy = 0]) => iyy)),
                            ixy: Math.sumPrecise(loops.map(FloBoolean.getProdMomentOfInertia)),
                            principalAxes: {
                                eigenValues: [axes.eigenValues[0] ?? 0, axes.eigenValues[1] ?? 0] as const,
                                eigenVectors: [Point.fromTuple(axes.eigenVectors[0] ?? [1, 0]), Point.fromTuple(axes.eigenVectors[1] ?? [0, 1])] as const,
                            },
                        };
                    }),
                );
            }),
        ),
    containsLoop: (inner: Path, outer: Path): boolean =>
        Option.match(Option.all([Array.head(inner.toBeziers(true)), Array.head(outer.toBeziers(true))]), {
            onNone: () => false,
            onSome: ([innerLoop, outerLoop]) => {
                const maxCoordinate = maxLoopCoordinate([innerLoop, outerLoop]);
                return maxCoordinate > 0 && FloBoolean.isLoopInLoop(Math.ceil(Math.log2(maxCoordinate)), innerLoop, outerLoop);
            },
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
