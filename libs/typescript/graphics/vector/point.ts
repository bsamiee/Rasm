import { Number, Option, Schema } from 'effect';
import { grahamScan } from 'flo-graham-scan';
import { ccw } from 'flo-vector2d';

// --- [MODELS] --------------------------------------------------------------------------

class Point extends Schema.Opaque<Point>()(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })) {
    // --- [CONSTRUCTORS]

    static readonly zero: Point = { x: 0, y: 0 };
    static readonly of = (x: number, y: number): Point => ({ x, y });
    static readonly fromTuple = ([x = 0, y = 0]: readonly number[]): Point => ({ x, y });
    static readonly toTuple = ({ x, y }: Point): [number, number] => [x, y];

    // --- [ARITHMETIC]

    static readonly add = (a: Point, b: Point): Point => ({ x: a.x + b.x, y: a.y + b.y });
    static readonly sub = (a: Point, b: Point): Point => ({ x: a.x - b.x, y: a.y - b.y });
    static readonly scale = (point: Point, factor: number): Point => ({ x: point.x * factor, y: point.y * factor });
    static readonly dot = (a: Point, b: Point): number => a.x * b.x + a.y * b.y;
    static readonly cross = (a: Point, b: Point): number => a.x * b.y - a.y * b.x;
    static override readonly length = ({ x, y }: Point): number => Math.hypot(x, y);
    static readonly distance = (a: Point, b: Point): number => Math.hypot(b.x - a.x, b.y - a.y);
    static readonly distanceSquared = (a: Point, b: Point): number => (b.x - a.x) ** 2 + (b.y - a.y) ** 2;

    // --- [GEOMETRY]

    static readonly normalize = ({ x, y }: Point): Option.Option<Point> => Option.liftPredicate(Math.hypot(x, y), (magnitude) => magnitude > 0 && Number.Number.isFinite(magnitude)).pipe(Option.map((magnitude) => Point.of(x / magnitude, y / magnitude)));
    static readonly lerp = (a: Point, b: Point, t: number): Point => ({ x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t });
    static readonly orient = (a: Point, b: Point, c: Point): number => ccw(Point.toTuple(a), Point.toTuple(b), Point.toTuple(c));
    static readonly convexHull = (points: readonly Point[], includeRedundant = false): readonly Point[] => (grahamScan(points.map(Point.toTuple), includeRedundant) ?? []).map(Point.fromTuple);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Point };
