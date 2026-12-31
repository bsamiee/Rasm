import { Array, Effect, Function, Iterable, Number, Option, Schema, SchemaIssue, SchemaTransformation, Struct, UndefinedOr } from 'effect';
import { Point } from '#/primitives/point';
import type { Transform } from '#/primitives/transform';

// --- [VALUES] --------------------------------------------------------------------------

const EXTENTS = Struct.makeReducer({ minX: Number.ReducerMin, minY: Number.ReducerMin, maxX: Number.ReducerMax, maxY: Number.ReducerMax });
const BOUNDS = UndefinedOr.makeReducer(EXTENTS);
const OVERLAP = Struct.makeReducer({ minX: Number.ReducerMax, minY: Number.ReducerMax, maxX: Number.ReducerMin, maxY: Number.ReducerMin });
const VIEW_BOX = new RegExp(String.raw`^\s*${Array.makeBy(4, Function.constant(String.raw`([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?)`)).join(String.raw`(?:\s*,\s*|\s+)`)}\s*$`, 'iu');

// --- [TYPES] ---------------------------------------------------------------------------

type Extents = Pick<Box, 'minX' | 'minY' | 'maxX' | 'maxY'>;

const Extent = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Size = Schema.Struct({ width: Extent, height: Extent });

class Box extends Schema.Class<Box, { readonly brand: unique symbol }>('Box')({ x: Schema.Finite, y: Schema.Finite, ...Size.fields }) {
    static readonly Extent = Extent;
    static readonly Size = Size;
    static readonly NonEmpty = Box.check(Schema.makeFilter((box) => !box.isEmpty, { expected: 'box of positive width and height' }));

    static readonly ViewBox = Schema.String.pipe(
        Schema.decodeTo(
            Box,
            SchemaTransformation.transformEffect({
                decode: (text, options) =>
                    Option.match(Option.fromNullishOr(VIEW_BOX.exec(text)), {
                        onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'four SVG viewBox numbers' }, text, options)),
                        onSome: ([, x, y, width, height]) => Effect.succeed({ x: Number.Number(x), y: Number.Number(y), width: Number.Number(width), height: Number.Number(height) }),
                    }),
                encode: ({ x, y, width, height }) => Effect.succeed([x, y, width, height].join(' ')),
            }),
        ),
    );

    static readonly zero = Box.make({ x: 0, y: 0, width: 0, height: 0 });

    static readonly fromTuple = ([minX, minY, maxX, maxY]: readonly [minX: number, minY: number, maxX: number, maxY: number]): Box => Box.fromBounds({ minX, minY, maxX, maxY });
    static readonly fromBounds = ({ minX, minY, maxX, maxY }: Extents): Box => Box.make({ x: Math.min(minX, maxX), y: Math.min(minY, maxY), width: Math.abs(maxX - minX), height: Math.abs(maxY - minY) });
    static readonly around = ({ x, y }: Point, width: number, height = width): Box => Box.make({ x: x - width / 2, y: y - height / 2, width, height });

    static fromPoints(points: Array.NonEmptyReadonlyArray<Point>): Option.Some<Box>;
    static fromPoints(points: Iterable<Point>): Option.Option<Box>;
    static fromPoints(points: Iterable<Point>): Option.Option<Box> {
        return Box.unionAll(Iterable.map(points, ({ x, y }) => ({ minX: x, minY: y, maxX: x, maxY: y })));
    }

    static unionAll(extents: Array.NonEmptyReadonlyArray<Extents>): Option.Some<Box>;
    static unionAll(extents: Iterable<Extents>): Option.Option<Box>;
    static unionAll(extents: Iterable<Extents>): Option.Option<Box> {
        return Option.map(Option.fromUndefinedOr(BOUNDS.combineAll(extents)), Box.fromBounds);
    }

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

    get size(): typeof Size.Type {
        return { width: this.width, height: this.height };
    }

    get area(): number {
        return this.width * this.height;
    }

    get isEmpty(): boolean {
        return this.width === 0 || this.height === 0;
    }

    get magnitude(): number {
        return Math.max(Math.abs(this.minX), Math.abs(this.minY), Math.abs(this.maxX), Math.abs(this.maxY));
    }

    // --- [QUERIES]

    containsPoint(point: Point): boolean {
        return Number.between(point.x, { minimum: this.minX, maximum: this.maxX }) && Number.between(point.y, { minimum: this.minY, maximum: this.maxY });
    }

    containsBox(other: Box): boolean {
        return other.minX >= this.minX && other.maxX <= this.maxX && other.minY >= this.minY && other.maxY <= this.maxY;
    }

    intersects(other: Box): boolean {
        return this.minX <= other.maxX && this.maxX >= other.minX && this.minY <= other.maxY && this.maxY >= other.minY;
    }

    // --- [TRANSFORMS]

    union(other: Box): Box {
        return Box.fromBounds(EXTENTS.combine(this, other));
    }

    intersect(other: Box): Option.Option<Box> {
        return Option.liftPredicate(other, (candidate) => this.intersects(candidate)).pipe(Option.map((candidate) => Box.fromBounds(OVERLAP.combine(this, candidate))));
    }

    pad(horizontal: number, vertical = horizontal): Box {
        return this.resize(Math.max(0, this.width + 2 * horizontal), Math.max(0, this.height + 2 * vertical));
    }

    resize(width: number, height = width): Box {
        return Box.around(this.center, width, height);
    }

    inset(horizontal: number, vertical = horizontal): Option.Option<Box> {
        return decodeBox({ x: this.x + horizontal, y: this.y + vertical, width: this.width - 2 * horizontal, height: this.height - 2 * vertical });
    }

    translate({ x, y }: Point): Box {
        return Box.make({ ...this, x: this.x + x, y: this.y + y });
    }

    transform(matrix: Transform): Box {
        const corner = (x: number, y: number) => matrix.apply(Point.of(x, y));
        return Box.fromPoints([corner(this.minX, this.minY), corner(this.maxX, this.minY), corner(this.minX, this.maxY), corner(this.maxX, this.maxY)]).value;
    }

    // --- [CONVERSIONS]

    toTuple(): [minX: number, minY: number, maxX: number, maxY: number] {
        return [this.minX, this.minY, this.maxX, this.maxY];
    }

    toViewBox(): string {
        return encodeViewBox(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBox = Schema.decodeOption(Box);
const encodeViewBox = Schema.encodeSync(Box.ViewBox);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Box };
