import { assert, describe, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Array, Number, Option, Result, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 20 }));
const Side = Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 20 }));
const Rectangle = Schema.Struct({ x: Coordinate, y: Coordinate, width: Side, height: Side });

// --- [TESTS] ---------------------------------------------------------------------------

describe(SpatialIndex, () => {
    it.prop(
        'finds the boxes a scan of every box finds',
        { boxes: Schema.Array(Rectangle).check(Schema.isBetweenLength(1, 20)), query: Rectangle, point: Schema.Struct({ x: Coordinate, y: Coordinate }) },
        ({ boxes, query, point }) => {
            const index = SpatialIndex.of(boxes.map((box) => Box.make(box)));
            const meeting = boxes.flatMap(({ x, y, width, height }, position) => (x <= query.x + query.width && x + width >= query.x && y <= query.y + query.height && y + height >= query.y ? [position] : []));
            const reaches = boxes.map(({ x, y, width, height }) => Math.hypot(Math.max(x - point.x, 0, point.x - x - width), Math.max(y - point.y, 0, point.y - y - height)));
            const nearest = index.nearest(point, { maxResults: 3 });
            assert.deepStrictEqual([...index.search(Box.make(query))].toSorted(Number.Order), meeting);
            assert.deepStrictEqual(
                [...index.search(Box.make(query), (position) => position % 2 === 0)].toSorted(Number.Order),
                meeting.filter((position) => position % 2 === 0),
            );
            assert.strictEqual(index.collides(Box.make(query)), meeting.length > 0);
            assert.deepStrictEqual(Array.dedupe(nearest), nearest);
            assert.deepStrictEqual(
                nearest.flatMap((position) => reaches.slice(position, position + 1)),
                reaches.toSorted(Number.Order).slice(0, 3),
            );
        },
        { arbitrary: { seed: 42 } },
    );

    it('answers as before from bytes inside a larger buffer', () => {
        const index = SpatialIndex.of([Box.make({ x: 0, y: 0, width: 4, height: 3 }), Box.make({ x: 10, y: 2, width: 5, height: 6 }), Box.make({ x: 3, y: 2, width: 4, height: 4 })]);
        const { buffer } = Uint8Array.from([...Array.replicate(0, 16), ...new Uint8Array(index.toBuffer())]);
        const restored = SpatialIndex.fromBuffer(buffer, 16).pipe(
            Result.flatMap((embedded) => SpatialIndex.fromBuffer(embedded.toBuffer())),
            Result.getOrThrow,
        );
        assert.deepStrictEqual([...restored.search(Box.make({ x: 2, y: 1, width: 3, height: 3 }))].toSorted(Number.Order), [0, 2]);
        assert.deepStrictEqual(restored.nearest(Point.of(14, 6), { maxResults: 2 }), [1, 2]);
    });

    it('finds nothing in an index of no boxes, restored from its bytes', () => {
        const empty = Result.getOrThrow(SpatialIndex.fromBuffer(SpatialIndex.of([]).toBuffer()));
        const box = Box.make({ x: 0, y: 0, width: 10, height: 10 });
        assert.deepStrictEqual({ size: empty.size, bounds: empty.bounds, found: empty.search(box), collides: empty.collides(box), nearest: empty.nearest(Point.zero) }, { size: 0, bounds: Option.none(), found: [], collides: false, nearest: [] });
    });

    it.each([
        { fault: 'too few bytes', bytes: 3, offset: 0 },
        { fault: 'an offset before its start', bytes: 0, offset: -1 },
        { fault: 'an offset past its end', bytes: 0, offset: 1 },
    ])('refuses a buffer with $fault', ({ bytes, offset }) => {
        assert.strictEqual(SpatialIndex.fromBuffer(new ArrayBuffer(bytes), offset).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Corrupt');
    });
});
