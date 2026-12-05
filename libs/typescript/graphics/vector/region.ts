import polybool, { GeometryEpsilon, PolyBool } from '@velipso/polybool';
import { booleanOpD, ClipType, EndType, FillRule as ClipperFillRule, inflatePathsD, JoinType, minkowskiDiffD, minkowskiSumD, rectClipD, rectClipLinesD } from 'clipper2-ts';
import { Array, Function, Option, Predicate, Schema, Struct } from 'effect';
import { maxAbsCoordinate, quadraticToCubic } from 'flo-bezier3';
import { boolean as floBoolean, get2ndMomentOfInertia, getCentroidOfWeightedPoints, getPrincipalAxes, getProdMomentOfInertia, getShapeArea, getShapeCentroid, isLoopInLoop, reverseShapeOrientation, simplifyPaths } from 'flo-boolean';
import type { Box } from '#/box';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIP_TYPES = {
    union: ClipType.Union,
    intersection: ClipType.Intersection,
    difference: ClipType.Difference,
    xor: ClipType.Xor,
} as const;

const FLO_OPS = {
    union: 'OR',
    intersection: 'AND',
    xor: 'XOR',
} as const;

const FILL_RULES = {
    evenodd: ClipperFillRule.EvenOdd,
    nonzero: ClipperFillRule.NonZero,
    positive: ClipperFillRule.Positive,
    negative: ClipperFillRule.Negative,
} as const;

const JOIN_TYPES = {
    miter: JoinType.Miter,
    square: JoinType.Square,
    bevel: JoinType.Bevel,
    round: JoinType.Round,
} as const;

const MINKOWSKI_OPS = {
    sum: minkowskiSumD,
    difference: minkowskiDiffD,
} as const;

const Operation = Schema.Literals(Struct.keys(CLIP_TYPES));
const FillRule = Schema.Literals(Struct.keys(FILL_RULES));
const Join = Schema.Literals(Struct.keys(JOIN_TYPES));
const MinkowskiOperation = Schema.Literals(Struct.keys(MINKOWSKI_OPS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const maxLoopCoordinate = (loops: readonly number[][][][]): number => loops.flat().reduce((max, curve) => Math.max(max, maxAbsCoordinate(curve)), 0);

const orientLoopsPositive = (loops: number[][][][]): number[][][][] => (loops.length > 0 && Math.sumPrecise(loops.map(getShapeArea)) < 0 ? loops.map(reverseShapeOrientation) : loops);

const loopsToPolyBoolShape = (instance: PolyBool, loops: readonly number[][][][]) => {
    const shape = instance.shape();
    for (const loop of loops.filter((item) => item.length > 0)) {
        const start = loop[0]?.[0] ?? [];
        shape.beginPath().moveTo(start[0] ?? 0, start[1] ?? 0);
        loop.forEach((curve) => {
            const cubic = curve.length === 3 ? quadraticToCubic(curve) : curve;
            if (Predicate.isTupleOf(4)(cubic)) {
                shape.bezierCurveTo(cubic[1][0] ?? 0, cubic[1][1] ?? 0, cubic[2][0] ?? 0, cubic[2][1] ?? 0, cubic[3][0] ?? 0, cubic[3][1] ?? 0);
            } else {
                const end = cubic.at(-1) ?? [];
                shape.lineTo(end[0] ?? 0, end[1] ?? 0);
            }
        });
        shape.closePath();
    }
    return shape;
};

const polyBoolDifference = (loopsA: readonly number[][][][], loopsB: readonly number[][][][], epsilon?: number): Path => {
    const instance = epsilon === undefined ? polybool : new PolyBool(new GeometryEpsilon(epsilon));
    const combined = loopsToPolyBoolShape(instance, loopsA).combine(loopsToPolyBoolShape(instance, loopsB)).difference();
    const raw = Path.build((pen) => {
        combined.output({
            beginPath: Function.constVoid,
            moveTo: (x, y) => {
                pen.moveTo(x, y);
            },
            lineTo: (x, y) => {
                pen.lineTo(x, y);
            },
            bezierCurveTo: (c1x, c1y, c2x, c2y, x, y) => {
                pen.cubicTo(c1x, c1y, c2x, c2y, x, y);
            },
            closePath: () => {
                pen.close();
            },
        });
    });
    return Path.make({ contours: raw.contours.filter((contour) => contour.segments.length > 0) });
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
                  simplifyPaths(loops, options).flatMap((group) => group.map(Struct.get('beziers'))),
                  true,
              );
    },
    combineCurves: (operation: typeof Operation.Type, subject: Path, clip: Path, options?: { readonly epsilon?: number }): Path => {
        const loopsA = subject.toBeziers(true);
        const loopsB = clip.toBeziers(true);
        if (operation === 'difference' && loopsA.length === 0) {
            return Path.empty;
        }
        if (operation === 'difference') {
            return loopsB.length === 0 ? subject : polyBoolDifference(loopsA, loopsB, options?.epsilon);
        }
        if ((loopsA.length === 0 && loopsB.length === 0) || (operation === 'intersection' && (loopsA.length === 0 || loopsB.length === 0))) {
            return Path.empty;
        }
        const combined = [...orientLoopsPositive(loopsA), ...orientLoopsPositive(loopsB)];
        return maxLoopCoordinate(combined) === 0 ? Path.empty : Path.fromBeziers(floBoolean(FLO_OPS[operation], combined), true);
    },
    combine: (
        operation: typeof Operation.Type,
        subject: Path,
        clip: Path,
        options?: {
            readonly fillRule?: typeof FillRule.Type;
            readonly tolerance?: number;
            readonly precision?: number;
        },
    ): Path => {
        const metrics = Clipper.adaptiveMetrics([subject, clip]);
        const tolerance = options?.tolerance ?? metrics.tolerance;
        const subjectPolys = Clipper.toPaths(subject, tolerance, true);
        const clipPolys = Clipper.toPaths(clip, tolerance, true);
        return subjectPolys.length === 0 && clipPolys.length === 0 ? Path.empty : Clipper.fromPaths(booleanOpD(CLIP_TYPES[operation], subjectPolys, clipPolys, FILL_RULES[options?.fillRule ?? 'nonzero'], options?.precision ?? metrics.precision), true);
    },
    offset: (
        path: Path,
        delta: number,
        options?: {
            readonly join?: typeof Join.Type;
            readonly miterLimit?: number;
            readonly tolerance?: number;
            readonly precision?: number;
            readonly arcTolerance?: number;
        },
    ): Path => {
        const metrics = Clipper.adaptiveMetrics([path]);
        const polys = Clipper.toPaths(path, options?.tolerance ?? metrics.tolerance, true);
        return polys.length === 0 ? Path.empty : Clipper.fromPaths(inflatePathsD(polys, delta, JOIN_TYPES[options?.join ?? 'miter'], EndType.Polygon, options?.miterLimit, options?.precision ?? metrics.precision, options?.arcTolerance), true);
    },
    minkowski: (
        operation: typeof MinkowskiOperation.Type,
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
        const [patternPoly] = Clipper.toPaths(pattern, tolerance, true);
        const [targetPoly] = Clipper.toPaths(path, tolerance, closed);
        return patternPoly === undefined || targetPoly === undefined ? Path.empty : Clipper.fromPaths(MINKOWSKI_OPS[operation](patternPoly, targetPoly, closed, options?.precision ?? metrics.precision), true);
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
    }> => {
        const loops = path.toBeziers(true);
        if (!Array.isReadonlyArrayNonEmpty(loops) || maxLoopCoordinate(loops) === 0) {
            return Option.none();
        }
        const areas = loops.map(getShapeArea);
        const totalArea = Math.sumPrecise(areas);
        if (totalArea === 0 || !Number.isFinite(totalArea)) {
            return Option.none();
        }
        const secondMoments = loops.map(get2ndMomentOfInertia);
        const axes = getPrincipalAxes(Array.headNonEmpty(loops));
        return Option.some({
            area: totalArea,
            centroid: Point.fromTuple(getCentroidOfWeightedPoints(loops.map(getShapeCentroid), areas)),
            ixx: Math.sumPrecise(secondMoments.map(([ixx = 0]) => ixx)),
            iyy: Math.sumPrecise(secondMoments.map(([, iyy = 0]) => iyy)),
            ixy: Math.sumPrecise(loops.map(getProdMomentOfInertia)),
            principalAxes: {
                eigenValues: [axes.eigenValues[0] ?? 0, axes.eigenValues[1] ?? 0],
                eigenVectors: [Point.fromTuple(axes.eigenVectors[0] ?? [1, 0]), Point.fromTuple(axes.eigenVectors[1] ?? [0, 1])],
            },
        });
    },
    containsLoop: (inner: Path, outer: Path): boolean => {
        const [innerLoop] = inner.toBeziers(true);
        const [outerLoop] = outer.toBeziers(true);
        if (innerLoop === undefined || outerLoop === undefined) {
            return false;
        }
        const maxCoord = maxLoopCoordinate([innerLoop, outerLoop]);
        return maxCoord > 0 && isLoopInLoop(Math.ceil(Math.log2(maxCoord)), innerLoop, outerLoop);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Region };
