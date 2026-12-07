import { Function, Number, Option, Result, Schema, Struct } from 'effect';
import { VectorError } from '#/errors';
import { Point } from '#/point';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NUMBER = /^[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?$/iu;
const EXTENTS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });

// --- [MODELS] --------------------------------------------------------------------------

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class Size extends Schema.Opaque<Size>()(Schema.Struct({ width: NonNegative, height: NonNegative })) {}

class Box extends Schema.Class<Box, { readonly brand: unique symbol }>('Box')({
    x: Schema.Finite,
    y: Schema.Finite,
    ...Size.fields,
}) {
    // --- [SCHEMAS]

    static readonly Size = Size;

    // --- [CONSTRUCTORS]

    static readonly zero = Box.make({ x: 0, y: 0, width: 0, height: 0 });
    static readonly of = (x: number, y: number, width: number, height: number): Box => Box.make({ x, y, width, height });
    static readonly fromBounds = (minX: number, minY: number, maxX: number, maxY: number): Box => Box.make({ x: Math.min(minX, maxX), y: Math.min(minY, maxY), width: Math.abs(maxX - minX), height: Math.abs(maxY - minY) });
    static readonly fromPoints = (points: Iterable<Point>): Option.Option<Box> => Box.unionAll(Iterator.from(points).map(({ x, y }) => ({ minX: x, minY: y, maxX: x, maxY: y })));
    static readonly centered = (box: Box, width: number, height = width): Box => Box.make({ x: box.x + (box.width - width) / 2, y: box.y + (box.height - height) / 2, width, height });
    static readonly unionAll = (extents: Iterable<Pick<Box, 'minX' | 'minY' | 'maxX' | 'maxY'>>): Option.Option<Box> => Option.liftPredicate(EXTENTS.combineAll(extents), ({ minX }) => Number.Number.isFinite(minX)).pipe(Option.map(({ minX, minY, maxX, maxY }) => Box.fromBounds(minX, minY, maxX, maxY)));
    static readonly parseViewBox = (text: string): Result.Result<Box, VectorError> => {
        const tokens = text.trim().split(/\s*,\s*|\s+/u);
        const [x, y, width, height] = tokens.map(Number.Number);
        return Result.liftPredicate({ x, y, width, height }, () => tokens.length === 4 && tokens.every((token) => SVG_NUMBER.test(token)), Function.constUndefined).pipe(Result.flatMap(Schema.decodeUnknownResult(Box)), Result.mapError(VectorError.of('InvalidViewBox', text)));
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
        return Option.liftPredicate(other, (candidate) => this.intersects(candidate)).pipe(Option.map((candidate) => Box.fromBounds(Math.max(this.minX, candidate.minX), Math.max(this.minY, candidate.minY), Math.min(this.maxX, candidate.maxX), Math.min(this.maxY, candidate.maxY))));
    }
    pad(horizontal: number, vertical = horizontal): Box {
        return Box.centered(this, Math.max(0, this.width + 2 * horizontal), Math.max(0, this.height + 2 * vertical));
    }
    inset(horizontal: number, vertical = horizontal): Option.Option<Box> {
        return Schema.decodeOption(Box)({ x: this.x + horizontal, y: this.y + vertical, width: this.width - 2 * horizontal, height: this.height - 2 * vertical });
    }
    corners(): readonly [Point, Point, Point, Point] {
        return [Point.of(this.minX, this.minY), Point.of(this.maxX, this.minY), Point.of(this.maxX, this.maxY), Point.of(this.minX, this.maxY)];
    }
    toViewBox(): string {
        return `${this.x} ${this.y} ${this.width} ${this.height}`;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Box };
