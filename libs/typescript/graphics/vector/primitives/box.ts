import { Array, Function, Number, Option, Schema, SchemaTransformation, Struct } from 'effect';
import { Point } from '#/primitives/point';

// --- [TYPES] ---------------------------------------------------------------------------

type Extents = Pick<Box, 'minX' | 'minY' | 'maxX' | 'maxY'>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENTS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });
const OVERLAP = Struct.makeReducer({ minX: Number.ReducerMax, minY: Number.ReducerMax, maxX: Number.ReducerMin, maxY: Number.ReducerMin });
const VIEW_BOX = new RegExp(String.raw`^\s*${Array.makeBy(4, Function.constant(String.raw`[+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?`)).join(String.raw`(?:\s*,\s*|\s+)`)}\s*$`, 'iu');
const viewBoxText = ({ x, y, width, height }: { readonly x: number; readonly y: number; readonly width: number; readonly height: number }): string => [x, y, width, height].join(' ');

// --- [MODELS] --------------------------------------------------------------------------

const Extent = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

class Size extends Schema.Opaque<Size>()(Schema.Struct({ width: Extent, height: Extent })) {}

class Box extends Schema.Class<Box, { readonly brand: unique symbol }>('Box')({
    x: Schema.Finite,
    y: Schema.Finite,
    ...Size.fields,
}) {
    // --- [SCHEMAS]

    static readonly Extent = Extent;
    static readonly Size = Size;
    static readonly NonEmpty = Box.check(Schema.makeFilter((box) => !box.isEmpty, { expected: 'box of positive width and height' }));
    static readonly ViewBox = Schema.String.check(Schema.isPattern(VIEW_BOX)).pipe(
        Schema.decodeTo(
            Box,
            SchemaTransformation.transform({
                decode: (text) => {
                    const [x = 0, y = 0, width = 0, height = 0] = text
                        .trim()
                        .split(/\s*,\s*|\s+/u)
                        .map(Number.Number);
                    return { x, y, width, height };
                },
                encode: viewBoxText,
            }),
        ),
    );

    // --- [CONSTRUCTORS]

    static readonly zero = Box.make({ x: 0, y: 0, width: 0, height: 0 });
    static readonly fromBounds = ({ minX, minY, maxX, maxY }: Extents): Box => Box.make({ x: Math.min(minX, maxX), y: Math.min(minY, maxY), width: Math.abs(maxX - minX), height: Math.abs(maxY - minY) });
    static readonly centered = (box: Box, width: number, height = width): Box => Box.make({ x: box.x + (box.width - width) / 2, y: box.y + (box.height - height) / 2, width, height });
    static fromPoints(points: Array.NonEmptyReadonlyArray<Point>): Option.Some<Box>;
    static fromPoints(points: Iterable<Point>): Option.Option<Box>;
    static fromPoints(points: Iterable<Point>): Option.Option<Box> {
        const bounds = { minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity };
        const count = Array.reduce(points, 0, (total, { x, y }) => {
            bounds.minX = Math.min(bounds.minX, x);
            bounds.minY = Math.min(bounds.minY, y);
            bounds.maxX = Math.max(bounds.maxX, x);
            bounds.maxY = Math.max(bounds.maxY, y);
            return total + 1;
        });
        return count === 0 ? Option.none() : Option.some(Box.fromBounds(bounds));
    }
    static unionAll(extents: Array.NonEmptyReadonlyArray<Extents>): Option.Some<Box>;
    static unionAll(extents: Iterable<Extents>): Option.Option<Box>;
    static unionAll(extents: Iterable<Extents>): Option.Option<Box> {
        const bounds = { minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity };
        const count = Array.reduce(extents, 0, (total, { minX, minY, maxX, maxY }) => {
            bounds.minX = Math.min(bounds.minX, minX);
            bounds.minY = Math.min(bounds.minY, minY);
            bounds.maxX = Math.max(bounds.maxX, maxX);
            bounds.maxY = Math.max(bounds.maxY, maxY);
            return total + 1;
        });
        return count === 0 ? Option.none() : Option.some(Box.fromBounds(bounds));
    }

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
    get reach(): number {
        return Math.max(Math.abs(this.minX), Math.abs(this.minY), Math.abs(this.maxX), Math.abs(this.maxY));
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
        return Box.fromBounds(EXTENTS.combine(this, other));
    }
    intersect(other: Box): Option.Option<Box> {
        return Option.liftPredicate(other, (candidate) => this.intersects(candidate)).pipe(Option.map((candidate) => Box.fromBounds(OVERLAP.combine(this, candidate))));
    }
    pad(horizontal: number, vertical = horizontal): Box {
        return Box.centered(this, Math.max(0, this.width + 2 * horizontal), Math.max(0, this.height + 2 * vertical));
    }
    inset(horizontal: number, vertical = horizontal): Option.Option<Box> {
        return decodeBox({ x: this.x + horizontal, y: this.y + vertical, width: this.width - 2 * horizontal, height: this.height - 2 * vertical });
    }
    toViewBox(): string {
        return viewBoxText(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBox = Schema.decodeOption(Box);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Box };
