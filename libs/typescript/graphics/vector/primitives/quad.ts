import { Array, Schema } from 'effect';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';

// --- [MODELS] --------------------------------------------------------------------------

class Quad extends Schema.Class<Quad, { readonly brand: unique symbol }>('Quad')({
    upperLeft: Point,
    upperRight: Point,
    lowerLeft: Point,
    lowerRight: Point,
}) {
    // --- [CONSTRUCTORS]

    static readonly fromBox = ({ minX, minY, maxX, maxY }: Box): Quad => Quad.make({ upperLeft: Point.of(minX, minY), upperRight: Point.of(maxX, minY), lowerLeft: Point.of(minX, maxY), lowerRight: Point.of(maxX, maxY) });

    // --- [OPERATIONS]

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
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quad };
