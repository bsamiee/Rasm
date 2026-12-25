import { Array, Number, Option, Order, Result, Schema, UndefinedOr } from 'effect';
import Flatbush from 'flatbush';
import { VectorError } from '#/errors';
import { Box } from '#/primitives/box';
import type { Point } from '#/primitives/point';

// --- [TYPES] ---------------------------------------------------------------------------

class SpatialIndex<out Item> {
    readonly #items: readonly Item[];
    readonly #tree: Flatbush | undefined;

    private constructor(items: readonly Item[], tree: Flatbush | undefined) {
        this.#items = items;
        this.#tree = tree;
    }

    static readonly of = <A>(items: readonly A[], box: (item: A) => Box, nodeSize?: number): SpatialIndex<A> => {
        const tree = items.length === 0 ? undefined : new Flatbush(items.length, nodeSize);
        items.forEach((item) => {
            const { minX, minY, maxX, maxY } = box(item);
            tree?.add(minX, minY, maxX, maxY);
        });
        tree?.finish();
        return new SpatialIndex(items, tree);
    };

    static readonly fromBuffer = <A>(buffer: ArrayBufferLike, items: readonly A[], byteOffset = 0): Result.Result<SpatialIndex<A>, VectorError> =>
        Result.try(() => new SpatialIndex(items, byteOffset === buffer.byteLength ? undefined : Flatbush.from(buffer, byteOffset))).pipe(
            Result.filterOrFail(
                ({ size }) => isNatural(byteOffset) && size === items.length,
                () => `${items.length} items at byte ${byteOffset}`,
            ),
            Result.mapError(VectorError.from({ _tag: 'Corrupt' }, 'spatial index buffer')),
        );

    get size(): number {
        return this.#tree?.numItems ?? 0;
    }
    get bounds(): Option.Option<Box> {
        return Option.map(Option.fromUndefinedOr(this.#tree), Box.fromBounds);
    }

    search({ minX, minY, maxX, maxY }: Box, filter?: (item: Item) => boolean): readonly Item[] {
        return this.#held(this.#tree?.search(minX, minY, maxX, maxY, this.#tested(filter)));
    }
    collides({ minX, minY, maxX, maxY }: Box, filter?: (item: Item) => boolean): boolean {
        return this.#tree?.collides(minX, minY, maxX, maxY, this.#tested(filter)) ?? false;
    }
    nearest({ x, y }: Point, { maxResults, maxDistance, filter }: { readonly maxResults?: number; readonly maxDistance?: number; readonly filter?: (item: Item) => boolean } = {}): readonly Item[] {
        return this.#held(this.#tree?.neighbors(x, y, maxResults, maxDistance, this.#tested(filter)));
    }
    closest<A extends { readonly distance: number }>(point: Point, measure: (item: Item) => A, maxDistance = Infinity): Option.Option<A> {
        return Array.head(this.nearest(point, { maxResults: 1, maxDistance })).pipe(
            Option.map((first) => {
                const seed = measure(first);
                const rivals = this.nearest(point, { maxDistance: Math.min(seed.distance, maxDistance), filter: (item) => item !== first });
                return Array.min([seed, ...rivals.map(measure)], BY_DISTANCE);
            }),
            Option.filter(({ distance }) => distance <= maxDistance),
        );
    }

    toBuffer(): ArrayBuffer {
        return UndefinedOr.match(this.#tree, { onUndefined: () => new ArrayBuffer(0), onDefined: ({ data, byteOffset, _indices }) => new Uint8Array(data, byteOffset, _indices.byteOffset + _indices.byteLength - byteOffset).slice().buffer });
    }

    #held(found: readonly number[] = []): readonly Item[] {
        return found.map((index) => Array.getUnsafe(this.#items, index));
    }
    #tested(filter: ((item: Item) => boolean) | undefined) {
        return filter && ((index: number) => filter(Array.getUnsafe(this.#items, index)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_DISTANCE = Order.mapInput(Number.Order, (measured: { readonly distance: number }) => measured.distance);

const isNatural = Schema.is(Schema.Natural);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpatialIndex };
