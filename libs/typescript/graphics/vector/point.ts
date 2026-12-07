import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Point extends Schema.Opaque<Point>()(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })) {
    // --- [CONSTRUCTORS]

    static readonly zero: Point = { x: 0, y: 0 };
    static readonly of = (x: number, y: number): Point => ({ x, y });
    static readonly fromTuple = ([x = 0, y = 0]: readonly number[]): Point => ({ x, y });
    static readonly toTuple = ({ x, y }: Point): [number, number] => [x, y];

    static readonly distance = (a: Point, b: Point): number => Math.hypot(b.x - a.x, b.y - a.y);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Point };
