import { assert, it } from '@effect/vitest';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Snapping } from '@rasm/web-ui/pan-zoom/snapping';
import { Option } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const { Points, Edges, Lattice } = Snapping.cases;

// --- [FIXTURES] ------------------------------------------------------------------------

const item = { size: { width: 20, height: 10 }, scale: 1, excludedIds: ['self'], targetId: Option.none<string>() };

// --- [TESTS] ---------------------------------------------------------------------------

it('stays on a port until the pointer leaves its release radius or another is clearly nearer', () => {
    const ports = Points.make({
        targets: [
            { id: 'self', position: Point.of(0, 0) },
            { id: 'left', position: Point.of(0, 1) },
            { id: 'right', position: Point.of(18, 1) },
        ],
    });
    const targetIdAt = (x: number, targetId: Option.Option<string>, scale = 1) => Option.getOrUndefined(Snapping.resolve(ports, { ...item, position: Point.of(x, 1), targetId, scale }).targetId);
    const left = Option.some('left');
    assert.deepStrictEqual([targetIdAt(8, Option.none()), targetIdAt(9, Option.none()), targetIdAt(9, left), targetIdAt(9.5, left), targetIdAt(11, left), targetIdAt(3, Option.none(), 4)], ['left', undefined, 'left', 'left', 'right', undefined]);
    assert.deepStrictEqual(Snapping.resolve(ports, { ...item, position: Point.of(6, 2) }).position, Point.of(0, 1));
});

it('lines an item up with the edges of its neighbors and draws each guide across both', () => {
    const neighbors = Edges.make({
        neighbors: [
            { id: 'self', box: Box.make({ x: 2, y: 2, width: 20, height: 10 }) },
            { id: 'note', box: Box.make({ x: 100, y: 0, width: 50, height: 40 }) },
        ],
    });
    const { position, guides } = Snapping.resolve(neighbors, { ...item, position: Point.of(128, 57) });
    assert.deepStrictEqual(position, Point.of(130, 57));
    assert.deepStrictEqual(guides, [{ axis: 'x', position: 150, start: 0, end: 67 }]);
    assert.deepStrictEqual(Snapping.resolve(neighbors, { ...item, scale: 4, position: Point.of(128, 57) }).guides, []);
});

it('rests on the crossings of a lattice whose sides differ', () => {
    assert.deepStrictEqual(Snapping.resolve(Lattice.make({ x: 24, y: 10 }), { ...item, position: Point.of(40, 14) }).position, Point.of(48, 10));
});
