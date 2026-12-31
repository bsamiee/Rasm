import { Number, Option, pipe, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Point extends Schema.Opaque<Point>()(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })) {
    static readonly zero: Point = { x: 0, y: 0 };
    static readonly of = (x: number, y: number): Point => ({ x, y });
    static readonly polar = (angle: number, radius: number): Point => ({ x: radius * Math.cos(angle), y: radius * Math.sin(angle) });
    static readonly fromTuple = ([x = 0, y = 0]: readonly number[]): Point => ({ x, y });

    static readonly add = (a: Point, b: Point): Point => ({ x: a.x + b.x, y: a.y + b.y });
    static readonly subtract = (a: Point, b: Point): Point => ({ x: a.x - b.x, y: a.y - b.y });
    static readonly scale = ({ x, y }: Point, factor: number): Point => ({ x: x * factor, y: y * factor });
    static readonly lerp = (a: Point, b: Point, t: number): Point => ({ x: (1 - t) * a.x + t * b.x, y: (1 - t) * a.y + t * b.y });
    static readonly dot = (a: Point, b: Point): number => a.x * b.x + a.y * b.y;
    static readonly cross = (a: Point, b: Point): number => a.x * b.y - a.y * b.x;
    static readonly angle = (a: Point, b: Point): number => Option.match(Option.all([Point.normalize(a), Point.normalize(b)]), { onNone: () => 0, onSome: ([u, v]) => Math.atan2(Math.abs(Point.cross(u, v)), Point.dot(u, v)) });
    static readonly heading = ({ x, y }: Point): number => Math.atan2(y, x);
    static readonly perpendicular = ({ x, y }: Point): Point => ({ x: -y, y: x });
    static readonly distance = (a: Point, b: Point): number => Math.hypot(b.x - a.x, b.y - a.y);

    static readonly normalize = ({ x, y }: Point): Option.Option<Point> =>
        pipe(
            Math.max(Math.abs(x), Math.abs(y)),
            Option.liftPredicate(Number.isGreaterThan(0)),
            Option.map((extent) => Point.of(x / extent, y / extent)),
            Option.map((unit) => Point.scale(unit, 1 / Math.hypot(unit.x, unit.y))),
        );

    static readonly toTuple = ({ x, y }: Point): [number, number] => [x, y];
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Point };
