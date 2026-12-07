import { ClipperOffset, EndType, type JoinType, type Paths64, scalePaths64, scalePathsD } from 'clipper2-ts';
import { Array, Number, Option, Schema, Struct } from 'effect';
import type { Box } from '#/box';
import { Clipper } from '#/clipper';
import { Path } from '#/path';
import type { Point } from '#/point';

// --- [TYPES] ---------------------------------------------------------------------------

type Cap = 'butt' | 'square' | 'round';
type Join = 'miter' | 'bevel' | 'round';

interface StrokeOptions {
    readonly width: number;
    readonly cap?: Cap;
    readonly join?: Join;
    readonly miterLimit?: number;
    readonly tolerance?: number;
    readonly precision?: number;
    readonly arcTolerance?: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CAP_END_TYPES: Record<Cap, EndType> = { butt: EndType.Butt, square: EndType.Square, round: EndType.Round };
const JOIN_TYPES: Record<Join, JoinType> = Struct.omit(Clipper.joinTypes, ['square']);

// --- [MODELS] --------------------------------------------------------------------------

const Cap = Schema.Literals(Struct.keys(CAP_END_TYPES));
const Join = Schema.Literals(Struct.keys(JOIN_TYPES));

// --- [OPERATIONS] ----------------------------------------------------------------------

const expand = (path: Path, options: StrokeOptions): Path => (!path.isEmpty && Number.Number.isFinite(options.width) && options.width > 0 ? expandValid(path, options) : Path.empty);

const expandValid = (path: Path, options: StrokeOptions): Path => {
    const metrics = Clipper.adaptiveMetrics([path], { pad: options.width, minFeature: options.width / 2 });
    const precision = Number.clamp(options.precision ?? metrics.precision, { minimum: -8, maximum: 8 });
    const scale = 10 ** precision;
    const join = JOIN_TYPES[options.join ?? 'miter'];
    const { closed, open } = Clipper.partitionPaths(path, options.tolerance ?? metrics.tolerance, 2);
    const offset = new ClipperOffset(options.miterLimit ?? 4, scale * (options.arcTolerance ?? 0));
    const solution: Paths64 = [];
    offset.addPaths(scalePaths64(closed, scale), join, EndType.Joined);
    offset.addPaths(scalePaths64(open, scale), join, CAP_END_TYPES[options.cap ?? 'butt']);
    offset.execute((options.width / 2) * scale, solution);
    return closed.length === 0 && open.length === 0 ? Path.empty : Clipper.fromPaths(scalePathsD(solution, 1 / scale), true);
};

const dashNonEmpty = (path: Path, normalized: readonly number[], cycleLength: number, offset: number): Path => {
    const startPhase = (((Number.Number.isFinite(offset) ? offset : 0) % cycleLength) + cycleLength) % cycleLength;
    const [, cumulative] = Array.mapAccum(normalized, 0, (acc, value) => [acc + value, acc + value] as const);
    const startIndex = Math.max(
        0,
        cumulative.findIndex((end) => startPhase < end),
    );
    const initialPhase = startPhase - (cumulative[startIndex - 1] ?? 0);
    const singles = path.contours.map((contour) => Path.make({ contours: [contour] })).map((single) => ({ single, total: single.length() }));
    const maxTotal = Number.ReducerMax.combineAll([0, ...singles.map(Struct.get('total'))]);
    const reachable = Number.Number.isFinite(maxTotal) && maxTotal > 0 && maxTotal + cycleLength > maxTotal;
    const intervals = reachable
        ? Array.getSomes(
              Array.unfold({ distance: 0, index: startIndex, phase: initialPhase, stalled: 0 }, ({ distance, index, phase, stalled }) => {
                  const nextDistance = Math.min(maxTotal, distance + Math.max(0, (normalized[index % normalized.length] ?? 0) - phase));
                  const segment = index % 2 === 0 && nextDistance > distance ? Option.some([distance, nextDistance] as const) : Option.none();
                  const nextStalled = nextDistance > distance ? 0 : stalled + 1;
                  return distance >= maxTotal || stalled >= normalized.length ? Option.none() : Option.some([segment, { distance: nextDistance, index: index + 1, phase: 0, stalled: nextStalled }] as const);
              }),
          )
        : [];
    return reachable
        ? Path.make({
              contours: Array.cartesian(singles, intervals)
                  .filter(([{ total }, [from]]) => from < total)
                  .flatMap(([{ single, total }, [from, to]]) => single.slice(from, Math.min(to, total)).contours),
          })
        : path;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Stroke = {
    Cap,
    Join,
    expand,
    dash: (path: Path, pattern: readonly number[], offset = 0): Path => {
        const cleaned = pattern.filter((value) => Number.Number.isFinite(value) && value >= 0);
        const normalized = cleaned.length % 2 === 1 ? [...cleaned, ...cleaned] : cleaned;
        const cycleLength = Math.sumPrecise(normalized);
        return path.isEmpty || cleaned.length === 0 || !Number.Number.isFinite(cycleLength) || cycleLength <= 0 ? path : dashNonEmpty(path, normalized, cycleLength, offset);
    },
    contains: (path: Path, point: Point, width: number): boolean => !path.isEmpty && width >= 0 && Option.exists(path.closestPoint(point), ({ distance }) => distance <= width / 2),
    bounds: (path: Path, options: StrokeOptions): Option.Option<Box> => expand(path, options).bounds(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
