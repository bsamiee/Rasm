import { EndType, inflatePathsD } from 'clipper2-ts';
import { Array, Boolean, Number, Option, Schema, Struct } from 'effect';
import type { Box } from '#/box';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import type { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CAP_END_TYPES = {
    butt: EndType.Butt,
    square: EndType.Square,
    round: EndType.Round,
} as const;

const JOIN_TYPES = Struct.omit(Clipper.joinTypes, ['square']);
const Cap = Schema.Literals(Struct.keys(CAP_END_TYPES));
const Join = Schema.Literals(Struct.keys(JOIN_TYPES));

// --- [OPERATIONS] ----------------------------------------------------------------------

const expand = (
    path: Path,
    options: {
        readonly width: number;
        readonly cap?: typeof Cap.Type;
        readonly join?: typeof Join.Type;
        readonly miterLimit?: number;
        readonly tolerance?: number;
        readonly precision?: number;
        readonly arcTolerance?: number;
    },
): Path =>
    Boolean.match(path.isEmpty || options.width <= 0, {
        onTrue: () => Path.empty,
        onFalse: () => {
            const metrics = Clipper.adaptiveMetrics([path], { pad: options.width });
            const precision = options.precision ?? metrics.precision;
            const halfWidth = options.width / 2;
            const join = JOIN_TYPES[options.join ?? 'miter'];
            const miterLimit = options.miterLimit ?? 4;
            const { closed, open } = Clipper.partitionPaths(path, options.tolerance ?? metrics.tolerance, 2);
            const closedExpanded = closed.length === 0 ? Path.empty : Clipper.fromPaths(inflatePathsD(closed, halfWidth, join, EndType.Joined, miterLimit, precision, options.arcTolerance), true);
            const openExpanded = open.length === 0 ? Path.empty : Clipper.fromPaths(inflatePathsD(open, halfWidth, join, CAP_END_TYPES[options.cap ?? 'butt'], miterLimit, precision, options.arcTolerance), true);
            return Path.concat(closedExpanded, openExpanded);
        },
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Stroke = {
    Cap,
    Join,
    expand,
    dash: (path: Path, pattern: readonly number[], offset = 0): Path => {
        const cleaned = pattern.filter((value) => Number.Number.isFinite(value) && value >= 0);
        const normalized = cleaned.length % 2 === 1 ? [...cleaned, ...cleaned] : cleaned;
        const cycleLength = Math.sumPrecise(normalized);
        return Boolean.match(path.isEmpty || cleaned.length === 0 || cycleLength <= 0, {
            onTrue: () => path,
            onFalse: () => {
                const startPhase = ((offset % cycleLength) + cycleLength) % cycleLength;
                const [, cumulative] = Array.mapAccum(normalized, 0, (acc, value) => [acc + value, acc + value] as const);
                const startIndex = Math.max(
                    0,
                    cumulative.findIndex((end) => startPhase < end),
                );
                const initialPhase = startPhase - (cumulative[startIndex - 1] ?? 0);
                const singles = path.contours.map((contour) => {
                    const single = Path.make({ contours: [contour] });
                    return { single, total: single.length() };
                });
                const maxTotal = Number.ReducerMax.combineAll([0, ...singles.map(Struct.get('total'))]);
                const intervals = Array.getSomes(
                    Array.unfold({ distance: 0, index: startIndex, phase: initialPhase }, ({ distance, index, phase }) =>
                        Boolean.match(distance >= maxTotal, {
                            onTrue: () => Option.none(),
                            onFalse: () => {
                                const nextDistance = Math.min(maxTotal, distance + Math.max(0, (normalized[index % normalized.length] ?? 0) - phase));
                                const segment = index % 2 === 0 && nextDistance > distance ? Option.some([distance, nextDistance] as const) : Option.none();
                                return Option.some([segment, { distance: nextDistance, index: index + 1, phase: 0 }] as const);
                            },
                        }),
                    ),
                );
                return Path.make({
                    contours: Array.cartesian(singles, intervals)
                        .filter(([{ total }, [from]]) => from < total)
                        .flatMap(([{ single, total }, [from, to]]) => single.slice(from, Math.min(to, total)).contours),
                });
            },
        });
    },
    contains: (path: Path, point: Point, width: number): boolean => !path.isEmpty && width >= 0 && Option.exists(path.closestPoint(point), ({ distance }) => distance <= width / 2),
    bounds: (path: Path, options: Parameters<typeof expand>[1]): Option.Option<Box> => expand(path, options).bounds(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
