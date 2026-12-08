import { Array, Number, Schema, Struct } from 'effect';
import { Box } from '#/box';
import { Path } from '#/path';
import { Point } from '#/point';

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

    corners(): readonly [Point, Point, Point, Point] {
        return [this.upperLeft, this.upperRight, this.lowerRight, this.lowerLeft];
    }
    bounds(): Box {
        const corners = this.corners();
        const xs = Array.map(corners, Struct.get('x'));
        const ys = Array.map(corners, Struct.get('y'));
        return Box.fromBounds({ minX: Array.min(xs, Number.Order), minY: Array.min(ys, Number.Order), maxX: Array.max(xs, Number.Order), maxY: Array.max(ys, Number.Order) });
    }
    center(): Point {
        const corners = this.corners();
        return Point.scale(Array.reduce(corners, Point.zero, Point.add), 1 / corners.length);
    }
    toPath(): Path {
        return Path.fromPolygons([this.corners()]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quad };
