import { Array, Number, Option, Predicate, pipe, Record, Schema, Struct } from 'effect';
import { fromTo, isReallyPoint, maxAbsCoordinate } from 'flo-bezier3';
import { ccw } from 'flo-vector2d';
import { Path } from '#/path';
import { Point } from '#/primitives/point';
import { Quad } from '#/primitives/quad';
import { Transform } from '#/primitives/transform';

// --- [VALUES] --------------------------------------------------------------------------

const BASIS = { x: { x: 1, y: 0, w: 0 }, y: { x: 0, y: 1, w: 0 }, w: { x: 0, y: 0, w: 1 } } as const satisfies Matrix;

// --- [TYPES] ---------------------------------------------------------------------------

type Homogeneous = { readonly x: number; readonly y: number; readonly w: number };

type Matrix = Record.ReadonlyRecord<keyof Homogeneous, Homogeneous>;

class Homography extends Schema.Class<Homography, { readonly brand: unique symbol }>('Homography')({ a: Schema.Finite, b: Schema.Finite, c: Schema.Finite, d: Schema.Finite, e: Schema.Finite, f: Schema.Finite, g: Schema.Finite, h: Schema.Finite, i: Schema.Finite }) {
    static readonly between = (from: Quad, to: Quad): Option.Option<Homography> =>
        square(from).pipe(
            Option.flatMap((unit) => unit.inverse()),
            Option.zipWith(square(to), (back, forth) => back.compose(forth)),
        );
    static readonly fromTransform = (transform: Transform): Homography => Homography.make({ ...Struct.pick(transform, Struct.keys(Transform.fields)), g: 0, h: 0, i: 1 });

    inverse(): Option.Option<Homography> {
        const matrix = columns(this);
        const { x, y, w } = Record.map(BASIS, (_, axis) => Record.map(matrix, Struct.get(axis)));
        const adjugate = { x: cross(y, w), y: cross(w, x), w: cross(x, y) };
        const determinant = Number.sumAll(Record.values(Record.map(x, (value, axis) => value * adjugate.x[axis])));
        return decodeHomography(fromColumns(Record.map(adjugate, (column) => Record.map(column, (value) => value / determinant))));
    }
    compose(next: Homography): Homography {
        return Homography.make(fromColumns(Record.map(columns(this), (column) => lift(next, column))));
    }
    apply(point: Point): Option.Option<Point> {
        return project(lift(this, { ...point, w: 1 }));
    }
    applyQuad(quad: Quad): Option.Option<Quad> {
        return pipe(
            Record.map(Struct.pick(quad, Struct.keys(Quad.fields)), (corner) => lift(this, { ...corner, w: 1 })),
            Option.liftPredicate((images) => hasOneSign(Record.values(images).map(Struct.get('w')))),
            Option.flatMap((images) => Option.all(Record.map(images, project))),
            Option.map((corners) => Quad.make(corners)),
        );
    }
    applyPath(path: Path, tolerance: typeof Path.Tolerance.Type): Option.Option<Path> {
        return pipe(
            Array.zipWith(path.contours, path.toBeziers(), ({ start, segments, closed }, curves) =>
                Option.liftPredicate(
                    curves,
                    Array.every((curve) => isClearOfHorizon(curve.map((control) => [lift(this, { ...Point.fromTuple(control), w: 1 }).w, 0]))),
                ).pipe(
                    Option.flatMap((visible) => Option.all({ start: this.apply(start), pieces: Option.all(visible.slice(0, segments.length).map((curve) => split(this, curve, tolerance))) })),
                    Option.map((image) => ({ start: image.start, segments: Path.fromBeziers([image.pieces.flat()]).contours.flatMap(Struct.get('segments')), closed })),
                ),
            ),
            Option.all,
            Option.map((contours) => Path.make({ contours })),
        );
    }
    toCss(): string {
        const { a, b, c, d, e, f, g, h, i } = this;
        return `matrix3d(${[a, b, 0, g, c, d, 0, h, 0, 0, 1, 0, e, f, 0, i].join(', ')})`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lift = ({ a, b, c, d, e, f, g, h, i }: Homography, { x, y, w }: Homogeneous): Homogeneous => ({ x: a * x + c * y + e * w, y: b * x + d * y + f * w, w: g * x + h * y + i * w });

const columns = (homography: Homography): Matrix => Record.map(BASIS, (axis) => lift(homography, axis));

const fromColumns = ({ x, y, w }: Matrix) => ({ a: x.x, b: x.y, c: y.x, d: y.y, e: w.x, f: w.y, g: x.w, h: y.w, i: w.w });

const cross = (p: Homogeneous, q: Homogeneous): Homogeneous => ({ x: p.y * q.w - p.w * q.y, y: p.w * q.x - p.x * q.w, w: p.x * q.y - p.y * q.x });

const decodePoint = Schema.decodeOption(Point);

const decodeHomography = Schema.decodeOption(Homography);

const project = ({ x, y, w }: Homogeneous): Option.Option<Point> => decodePoint({ x: x / w, y: y / w });

const hasOneSign = (values: readonly number[]): boolean => Math.abs(Number.sumAll(values.map(Math.sign))) === values.length;

const isClearOfHorizon = (weights: number[][]): boolean => {
    const values = weights.map(([weight = 0]) => weight);
    return hasOneSign(values) || (hasOneSign([...values.slice(0, 1), ...values.slice(-1)]) && !isReallyPoint(weights) && isClearOfHorizon(fromTo(weights, 0, 0.5)) && isClearOfHorizon(fromTo(weights, 0.5, 1)));
};

const split = (homography: Homography, piece: number[][], tolerance: number): Option.Option<number[][][]> =>
    pipe(
        Option.liftPredicate(piece, Array.isReadonlyArrayNonEmpty<number[]>),
        Option.map((controls) => Array.map(controls, (control) => lift(homography, { ...Point.fromTuple(control), w: 1 }))),
        Option.filter((images) => hasOneSign(images.map(Struct.get('w')))),
        Option.flatMap((images) => Option.map(Option.all(Array.map(images, project)), (points) => ({ weights: Array.map(images, ({ w }) => Math.abs(w)), points }))),
        Option.filter(({ weights, points }) => {
            const standard = Array.map(weights, (weight, index) => weight * (Array.headNonEmpty(weights) / Array.lastNonEmpty(weights)) ** (index / (weights.length - 1)));
            const diameter = Array.max(
                Array.flatMap(points, (p) => Array.map(points, (q) => Point.distance(p, q))),
                Number.Order,
            );
            return Predicate.isTupleOf(points, 2) || (Array.max(standard, Number.Order) / Array.min(standard, Number.Order) - 1) * diameter <= Math.max(tolerance, Path.Tolerance.binary32(maxAbsCoordinate(points.map(Point.toTuple))));
        }),
        Option.map(({ points }) => [points.map(Point.toTuple)]),
        Option.orElse(() =>
            pipe(
                Option.liftPredicate(piece, Predicate.not(isReallyPoint)),
                Option.flatMap((controls) => Option.zipWith(split(homography, fromTo(controls, 0, 0.5), tolerance), split(homography, fromTo(controls, 0.5, 1), tolerance), (left, right) => [...left, ...right])),
            ),
        ),
    );

const square = (quad: Quad): Option.Option<Homography> =>
    pipe(
        Option.liftPredicate(quad.corners, (corners) => hasOneSign(Array.window([...corners, ...corners.slice(0, 2)], 3).map(([p, q, r]) => ccw(Point.toTuple(p), Point.toTuple(q), Point.toTuple(r))))),
        Option.flatMap(([p0, p1, p2, p3]) => {
            const sum = Point.subtract(Point.add(p0, p2), Point.add(p1, p3));
            const d1 = Point.subtract(p1, p2);
            const d2 = Point.subtract(p3, p2);
            const g = Point.cross(sum, d2) / Point.cross(d1, d2);
            const h = Point.cross(d1, sum) / Point.cross(d1, d2);
            const horizontal = Point.add(Point.subtract(p1, p0), Point.scale(p1, g));
            const vertical = Point.add(Point.subtract(p3, p0), Point.scale(p3, h));
            return decodeHomography({ a: horizontal.x, b: horizontal.y, c: vertical.x, d: vertical.y, e: p0.x, f: p0.y, g, h, i: 1 });
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Homography };
