import { Array, Schema } from 'effect';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import type { Transform } from '#/primitives/transform';

// --- [TYPES] ---------------------------------------------------------------------------

class Quad extends Schema.Class<Quad, { readonly brand: unique symbol }>('Quad')({ upperLeft: Point, upperRight: Point, lowerLeft: Point, lowerRight: Point }) {
    static readonly fromBox = ({ minX, minY, maxX, maxY }: Box): Quad => Quad.make({ upperLeft: Point.of(minX, minY), upperRight: Point.of(maxX, minY), lowerLeft: Point.of(minX, maxY), lowerRight: Point.of(maxX, maxY) });

    static readonly fromTuple = ([ulx, uly, urx, ury, llx, lly, lrx, lry]: readonly [ulx: number, uly: number, urx: number, ury: number, llx: number, lly: number, lrx: number, lry: number]): Quad =>
        Quad.make({ upperLeft: Point.of(ulx, uly), upperRight: Point.of(urx, ury), lowerLeft: Point.of(llx, lly), lowerRight: Point.of(lrx, lry) });

    get corners(): readonly [Point, Point, Point, Point] {
        return [this.upperLeft, this.upperRight, this.lowerRight, this.lowerLeft];
    }

    get bounds(): Box {
        return Box.fromPoints(this.corners).value;
    }

    get center(): Point {
        const { corners } = this;
        return Point.scale(Array.reduce(corners, Point.zero, Point.add), 1 / corners.length);
    }

    map(f: (corner: Point) => Point): Quad {
        return Quad.make({ upperLeft: f(this.upperLeft), upperRight: f(this.upperRight), lowerLeft: f(this.lowerLeft), lowerRight: f(this.lowerRight) });
    }

    transform(matrix: Transform): Quad {
        return this.map((corner) => matrix.apply(corner));
    }

    toTuple(): [ulx: number, uly: number, urx: number, ury: number, llx: number, lly: number, lrx: number, lry: number] {
        return [...Point.toTuple(this.upperLeft), ...Point.toTuple(this.upperRight), ...Point.toTuple(this.lowerLeft), ...Point.toTuple(this.lowerRight)];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quad };
