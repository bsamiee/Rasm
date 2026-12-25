import { InternalClipper, type Paths64, scalePaths64, scalePathsD } from 'clipper2-ts';
import { Number, Option, Struct } from 'effect';
import type { Path } from '#/path';
import { Point } from '#/primitives/point';

// --- [TYPES] ---------------------------------------------------------------------------

class IntegerGrid {
    readonly #scale: number;

    constructor(...paths: readonly Path[]) {
        const magnitude = Number.sumAll(paths.map((path) => Option.match(path.bounds(), { onNone: () => 0, onSome: Struct.get('magnitude') })));
        this.#scale = magnitude > 0 ? 10 ** Math.floor(Math.log10(InternalClipper.maxCoordForSafeAreaProduct / magnitude)) : 1;
    }

    toInteger(polygons: Path): Paths64 {
        return scalePaths64(polygons.toPolygons(), this.#scale);
    }
    fromInteger(rings: Paths64): Point[][] {
        return scalePathsD(rings, 1 / this.#scale).map((ring) => ring.map(({ x, y }) => Point.of(x, y)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IntegerGrid };
