import { Array, Option, Result } from 'effect';
import Flatbush from 'flatbush';
import { Box } from '#/box';
import { VectorError } from '#/error';
import type { Point } from '#/point';

// --- [TYPES] ---------------------------------------------------------------------------

type BoxFilter = (index: number, x0: number, y0: number, x1: number, y1: number) => boolean;

// --- [SERVICES] ------------------------------------------------------------------------

class SpatialIndex {
    readonly #tree: Flatbush | undefined;

    private constructor(tree: Flatbush | undefined) {
        this.#tree = tree;
    }

    // --- [CONSTRUCTORS]

    static readonly empty = new SpatialIndex(undefined);

    static readonly of = (boxes: readonly Box[], options?: { readonly nodeSize?: number }): SpatialIndex =>
        Array.match(boxes, {
            onEmpty: () => SpatialIndex.empty,
            onNonEmpty: (items) => {
                const tree = new Flatbush(items.length, options?.nodeSize);
                items.forEach(({ minX, minY, maxX, maxY }) => {
                    tree.add(minX, minY, maxX, maxY);
                });
                tree.finish();
                return new SpatialIndex(tree);
            },
        });

    static readonly fromBuffer = (buffer: ArrayBufferLike, byteOffset = 0): Result.Result<SpatialIndex, VectorError> =>
        buffer.byteLength === 0 && byteOffset === 0
            ? Result.succeed(SpatialIndex.empty)
            : Result.try({
                  try: () => new SpatialIndex(Flatbush.from(buffer, byteOffset)),
                  catch: VectorError.of('InvalidBuffer', 'spatial index buffer'),
              });

    // --- [PROPERTIES]

    get size(): number {
        return this.#tree?.numItems ?? 0;
    }
    get bounds(): Option.Option<Box> {
        return Option.map(Option.fromUndefinedOr(this.#tree), ({ minX, minY, maxX, maxY }) => Box.fromBounds(minX, minY, maxX, maxY));
    }

    // --- [QUERIES]

    search(box: Box, filter?: BoxFilter): readonly number[] {
        return this.#tree?.search(box.minX, box.minY, box.maxX, box.maxY, filter) ?? [];
    }
    collides(box: Box, filter?: BoxFilter): boolean {
        return this.#tree?.collides(box.minX, box.minY, box.maxX, box.maxY, filter) ?? false;
    }
    nearest(point: Point, maxResults?: number, maxDistance?: number, filter?: (index: number) => boolean): readonly number[] {
        return this.#tree?.neighbors(point.x, point.y, maxResults, maxDistance, filter) ?? [];
    }

    // --- [SERIALIZATION]

    toBuffer(): ArrayBuffer {
        return this.#tree === undefined ? new ArrayBuffer(0) : new Uint8Array(this.#tree.data, this.#tree.byteOffset, treeByteLength(this.#tree)).slice().buffer;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const treeByteLength = (tree: Flatbush): number => {
    const parents = Array.unfold(Math.ceil(tree.numItems / tree.nodeSize), (n) => {
        const next = n === 1 ? 0 : Math.ceil(n / tree.nodeSize);
        return n === 0 ? Option.none() : Option.some([n, next] as const);
    });
    const numNodes = Math.sumPrecise([tree.numItems, ...parents]);
    return 8 + numNodes * (4 * tree.ArrayType.BYTES_PER_ELEMENT + tree.IndexArrayType.BYTES_PER_ELEMENT);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialIndex };
