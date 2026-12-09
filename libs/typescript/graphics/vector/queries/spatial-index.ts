import { Array, Function, Option, Result, Schema } from 'effect';
import Flatbush from 'flatbush';
import { VectorError } from '#/errors';
import { Box } from '#/primitives/box';
import type { Point } from '#/primitives/point';

// --- [MODELS] --------------------------------------------------------------------------

const isNatural = Schema.is(Schema.Natural);

// --- [SERVICES] ------------------------------------------------------------------------

class SpatialIndex {
    readonly #tree: Flatbush | undefined;

    private constructor(tree: Flatbush | undefined) {
        this.#tree = tree;
    }

    // --- [CONSTRUCTORS]

    static readonly of = (boxes: readonly Box[], nodeSize?: number): SpatialIndex =>
        new SpatialIndex(
            Option.liftPredicate(boxes, Array.isReadonlyArrayNonEmpty).pipe(
                Option.map((items) => {
                    const tree = new Flatbush(items.length, nodeSize);
                    items.forEach(({ minX, minY, maxX, maxY }) => {
                        tree.add(minX, minY, maxX, maxY);
                    });
                    tree.finish();
                    return tree;
                }),
                Option.getOrUndefined,
            ),
        );

    static readonly fromBuffer = (buffer: ArrayBufferLike, byteOffset = 0): Result.Result<SpatialIndex, VectorError> =>
        Result.liftPredicate(byteOffset, (offset) => isNatural(offset) && offset <= buffer.byteLength, Function.identity).pipe(
            Result.flatMap((offset) => Result.try(() => new SpatialIndex(offset === buffer.byteLength ? undefined : Flatbush.from(buffer, offset)))),
            Result.mapError(VectorError.from({ _tag: 'Corrupt' }, 'spatial index buffer')),
        );

    // --- [PROPERTIES]

    get size(): number {
        return this.#tree?.numItems ?? 0;
    }
    get bounds(): Option.Option<Box> {
        return Option.map(Option.fromUndefinedOr(this.#tree), Box.fromBounds);
    }

    // --- [QUERIES]

    search(box: Box, filter?: Parameters<Flatbush['search']>[4]): readonly number[] {
        return this.#tree?.search(box.minX, box.minY, box.maxX, box.maxY, filter) ?? [];
    }
    collides(box: Box, filter?: Parameters<Flatbush['collides']>[4]): boolean {
        return this.#tree?.collides(box.minX, box.minY, box.maxX, box.maxY, filter) ?? false;
    }
    nearest(point: Point, options?: { readonly maxResults?: number; readonly maxDistance?: number; readonly filter?: Parameters<Flatbush['neighbors']>[4] }): readonly number[] {
        return this.#tree?.neighbors(point.x, point.y, options?.maxResults, options?.maxDistance, options?.filter) ?? [];
    }

    // --- [SERIALIZATION]

    toBuffer(): ArrayBuffer {
        return Option.match(Option.fromUndefinedOr(this.#tree), {
            onNone: () => new ArrayBuffer(0),
            onSome: ({ data, byteOffset, _indices }) => new Uint8Array(data, byteOffset, _indices.byteOffset + _indices.byteLength - byteOffset).slice().buffer,
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialIndex };
