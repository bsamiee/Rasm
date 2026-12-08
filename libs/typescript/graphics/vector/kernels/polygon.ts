import { FillRule, InternalClipper, type Paths64, scalePaths64, scalePathsD } from 'clipper2-ts';
import { Array, Filter, Number, Option, Struct } from 'effect';
import { Path } from '#/path';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const fillRule = { nonzero: FillRule.NonZero, evenodd: FillRule.EvenOdd } as const satisfies Record<typeof Path.FillRule.Type, FillRule>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ring = ({ start, segments }: Path['contours'][number]) => [start, ...segments.map(Struct.get('to'))];

const grid = (paths: readonly Path[]) => {
    const reach = Number.sumAll(paths.map((path) => Option.match(path.bounds(), { onNone: () => 0, onSome: ({ minX, minY, maxX, maxY }) => Math.max(Math.abs(minX), Math.abs(minY), Math.abs(maxX), Math.abs(maxY)) })));
    const scale = reach > 0 ? 10 ** Math.floor(Math.log10(InternalClipper.maxCoordForSafeAreaProduct / reach)) : 1;
    return {
        scale,
        rings: (path: Path, tolerance: typeof Path.Tolerance.Type) => {
            const [closed, open] = Array.partition(path.flatten(tolerance).contours, Filter.fromPredicate(Struct.get('closed')));
            return { closed: scalePaths64(closed.map(ring), scale), open: scalePaths64(open.map(ring), scale) };
        },
        path: (rings: Paths64, closed = true) => Path.fromPolygons(scalePathsD(rings, 1 / scale).map(Array.map(({ x, y }) => Point.of(x, y))), closed),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const PolygonKernel = { fillRule, grid } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PolygonKernel };
