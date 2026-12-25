import { assert, describe, it, vi } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Array, Function, Number, Option, Result, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Coordinate = Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 20 }));
const Side = Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 20 }));
const Rectangle = Schema.Struct({ x: Coordinate, y: Coordinate, width: Side, height: Side });

// --- [TESTS] ---------------------------------------------------------------------------

describe(SpatialIndex, () => {
    it.prop(
        'finds the boxes a scan of every box finds',
        { boxes: Schema.Array(Rectangle).check(Schema.isBetweenLength(1, 20)), query: Rectangle, point: Schema.Struct({ x: Coordinate, y: Coordinate }) },
        ({ boxes, query, point }) => {
            const index = SpatialIndex.of([...boxes.keys()], (position) => Box.make(Array.getUnsafe(boxes, position)));
            const meeting = boxes.flatMap(({ x, y, width, height }, position) => (x <= query.x + query.width && x + width >= query.x && y <= query.y + query.height && y + height >= query.y ? [position] : []));
            const reaches = boxes.map(({ x, y, width, height }) => Math.hypot(Math.max(x - point.x, 0, point.x - x - width), Math.max(y - point.y, 0, point.y - y - height)));
            const nearest = index.nearest(point, { maxResults: 3 });
            const bounds = Box.make(query);
            assert.deepStrictEqual([...index.search(bounds)].toSorted(Number.Order), meeting);
            assert.deepStrictEqual(
                [...index.search(bounds, (position) => position % 2 === 0)].toSorted(Number.Order),
                meeting.filter((position) => position % 2 === 0),
            );
            assert.strictEqual(index.collides(bounds), meeting.length > 0);
            assert.deepStrictEqual(Array.dedupe(nearest), nearest);
            assert.deepStrictEqual(
                nearest.map((position) => reaches[position]),
                reaches.toSorted(Number.Order).slice(0, 3),
            );
        },
        { arbitrary: { seed: 42 } },
    );

    it('asks of few boxes beside those a search meets, however many there are', () => {
        const side = 100;
        const index = SpatialIndex.of(Array.makeBy(side ** 2, Function.identity), (cell) => Box.make({ x: cell % side, y: Math.floor(cell / side), width: 0.5, height: 0.5 }), { nodeSize: 16 });
        const accepts = vi.fn<(cell: number) => boolean>((cell) => cell >= 0);
        const nearest = index.nearest(Point.of(50.2, 50.2), { maxResults: 1, filter: accepts });
        assert.deepStrictEqual(nearest, [50 * side + 50]);
        assert.isBelow(accepts.mock.calls.length, 16 * Math.log(side ** 2));
    });

    it('hands workers the one buffer it reads itself', () => {
        const index = SpatialIndex.of([Box.zero], Function.identity, { shared: true });
        const buffer = index.toBuffer();
        assert.instanceOf(buffer, SharedArrayBuffer);
        assert.strictEqual(Result.getOrThrow(SpatialIndex.fromBuffer(buffer, ['room'])).toBuffer(), buffer);
    });

    it('answers as before from bytes inside a larger buffer', () => {
        const rooms = { hall: Box.make({ x: 0, y: 0, width: 4, height: 3 }), study: Box.make({ x: 10, y: 2, width: 5, height: 6 }), kitchen: Box.make({ x: 3, y: 2, width: 4, height: 4 }) };
        const names = Struct.keys(rooms);
        const index = SpatialIndex.of(names, (name) => rooms[name]);
        const { buffer } = Uint8Array.from([...Array.replicate(0, 16), ...new Uint8Array(index.toBuffer())]);
        const copy = SpatialIndex.fromBuffer(buffer, names, 16).pipe(
            Result.flatMap((offsetIndex) => SpatialIndex.fromBuffer(offsetIndex.toBuffer(), names)),
            Result.getOrThrow,
        );
        assert.sameMembers([...copy.search(Box.make({ x: 2, y: 1, width: 3, height: 3 }))], ['hall', 'kitchen']);
        assert.deepStrictEqual(copy.nearest(Point.of(14, 6), { maxResults: 2 }), ['study', 'kitchen']);
    });

    it('finds nothing in an index of no boxes, restored from its bytes', () => {
        const empty = Result.getOrThrow(SpatialIndex.fromBuffer(SpatialIndex.of([], () => Box.zero).toBuffer(), []));
        const box = Box.make({ x: 0, y: 0, width: 10, height: 10 });
        assert.deepStrictEqual({ size: empty.size, bounds: empty.bounds, search: empty.search(box), collides: empty.collides(box), nearest: empty.nearest(Point.zero) }, { size: 0, bounds: Option.none(), search: [], collides: false, nearest: [] });
    });

    it.each([
        { fault: 'too few bytes', buffer: new ArrayBuffer(3), offset: 0 },
        { fault: 'an offset before its start', buffer: new ArrayBuffer(0), offset: -1 },
        { fault: 'an offset past its end', buffer: new ArrayBuffer(0), offset: 1 },
        { fault: 'boxes for other items than the caller holds', buffer: SpatialIndex.of([Box.zero], Function.identity).toBuffer(), offset: 0 },
    ])('refuses a buffer with $fault', ({ buffer, offset }) => {
        assert.strictEqual(SpatialIndex.fromBuffer(buffer, [], offset).pipe(Result.flip, Result.getOrThrow).reason._tag, 'Corrupt');
    });
});
