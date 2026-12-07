import { Boolean, Number, Option, Result, Schema, Struct } from 'effect';
import { VectorError } from '#/error';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const SVG_NUMBER = /^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?$/iu;
const EXTENTS_REDUCER = Struct.makeReducer({
    minX: Number.ReducerMin,
    minY: Number.ReducerMin,
    maxX: Number.ReducerMax,
    maxY: Number.ReducerMax,
});

// --- [MODELS] --------------------------------------------------------------------------

class Size extends Schema.Opaque<Size>()(Schema.Struct({ width: NonNegative, height: NonNegative })) {}

class Box extends Schema.Class<Box, { readonly brand: unique symbol }>('Box')({
    x: Schema.Finite,
    y: Schema.Finite,
    ...Size.fields,
}) {
    // --- [SCHEMAS]

    static readonly Size = Size;
    static readonly zero = Box.make({ x: 0, y: 0, width: 0, height: 0 });

    // --- [CONSTRUCTORS]

    static readonly of = (x: number, y: number, width: number, height: number): Box => Box.make({ x, y, width, height });
    static readonly fromBounds = (minX: number, minY: number, maxX: number, maxY: number): Box => Box.make({ x: Math.min(minX, maxX), y: Math.min(minY, maxY), width: Math.abs(maxX - minX), height: Math.abs(maxY - minY) });
    static readonly fromPoints = (points: Iterable<Point>): Option.Option<Box> => extentsFrom(Iterator.from(points).map(({ x, y }) => ({ minX: x, minY: y, maxX: x, maxY: y })));
    static readonly centered = (box: Box, width: number, height = width): Box => Box.make({ x: box.x + (box.width - width) / 2, y: box.y + (box.height - height) / 2, width, height });
    static readonly unionAll = (boxes: Iterable<Box>): Option.Option<Box> => extentsFrom(boxes);
    static readonly parseViewBox = (text: string): Result.Result<Box, VectorError> => {
        const tokens = text.trim().split(/\s*,\s*|\s+/u);
        const fail = VectorError.of('InvalidViewBox', text);
        return Boolean.match(tokens.length === 4 && tokens.every((token) => SVG_NUMBER.test(token)), {
            onFalse: () => Result.fail(fail()),
            onTrue: () => {
                const [x, y, width, height] = tokens.map(Number.Number);
                return Schema.decodeUnknownResult(Box)({ x, y, width, height }).pipe(Result.mapError(fail));
            },
        });
    };

    // --- [BOUNDS]

    get minX(): number {
        return this.x;
    }
    get minY(): number {
        return this.y;
    }
    get maxX(): number {
        return this.x + this.width;
    }
    get maxY(): number {
        return this.y + this.height;
    }
    get center(): Point {
        return Point.of(this.x + this.width / 2, this.y + this.height / 2);
    }
    get size(): Size {
        return { width: this.width, height: this.height };
    }
    get area(): number {
        return this.width * this.height;
    }
    get isEmpty(): boolean {
        return this.width === 0 || this.height === 0;
    }

    // --- [OPERATIONS]

    containsPoint(point: Point): boolean {
        return Number.between(point.x, { minimum: this.minX, maximum: this.maxX }) && Number.between(point.y, { minimum: this.minY, maximum: this.maxY });
    }
    containsBox(other: Box): boolean {
        return other.minX >= this.minX && other.maxX <= this.maxX && other.minY >= this.minY && other.maxY <= this.maxY;
    }
    intersects(other: Box): boolean {
        return this.minX <= other.maxX && this.maxX >= other.minX && this.minY <= other.maxY && this.maxY >= other.minY;
    }
    union(other: Box): Box {
        return Box.fromBounds(Math.min(this.minX, other.minX), Math.min(this.minY, other.minY), Math.max(this.maxX, other.maxX), Math.max(this.maxY, other.maxY));
    }
    intersect(other: Box): Option.Option<Box> {
        const minX = Math.max(this.minX, other.minX);
        const minY = Math.max(this.minY, other.minY);
        const maxX = Math.min(this.maxX, other.maxX);
        const maxY = Math.min(this.maxY, other.maxY);
        return maxX < minX || maxY < minY ? Option.none() : Option.some(Box.fromBounds(minX, minY, maxX, maxY));
    }
    pad(horizontal: number, vertical = horizontal): Box {
        return Box.make({
            x: this.x - horizontal,
            y: this.y - vertical,
            width: Math.max(0, this.width + 2 * horizontal),
            height: Math.max(0, this.height + 2 * vertical),
        });
    }
    inset(horizontal: number, vertical = horizontal): Option.Option<Box> {
        const width = this.width - 2 * horizontal;
        const height = this.height - 2 * vertical;
        return width < 0 || height < 0 ? Option.none() : Option.some(Box.make({ x: this.x + horizontal, y: this.y + vertical, width, height }));
    }
    translate(dx: number, dy: number): Box {
        return Box.make({ x: this.x + dx, y: this.y + dy, width: this.width, height: this.height });
    }
    scale(sx: number, sy = sx): Box {
        return Box.fromBounds(this.minX * sx, this.minY * sy, this.maxX * sx, this.maxY * sy);
    }
    corners(): readonly [Point, Point, Point, Point] {
        return [Point.of(this.minX, this.minY), Point.of(this.maxX, this.minY), Point.of(this.maxX, this.maxY), Point.of(this.minX, this.maxY)];
    }
    toViewBox(): string {
        return `${this.x} ${this.y} ${this.width} ${this.height}`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const extentsFrom = (items: Iterable<{ readonly minX: number; readonly minY: number; readonly maxX: number; readonly maxY: number }>): Option.Option<Box> => {
    const { minX, minY, maxX, maxY } = EXTENTS_REDUCER.combineAll(items);
    return Number.Number.isFinite(minX) ? Option.some(Box.fromBounds(minX, minY, maxX, maxY)) : Option.none();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Box };
