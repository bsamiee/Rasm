import { assert, describe, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { DragPlacement } from '@rasm/web-interaction/drag/placement';
import { Array, Equal, HashSet, Option, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const { Place, Refusal } = DragPlacement;

// --- [TYPES] ---------------------------------------------------------------------------

type Area = Parameters<ReturnType<typeof DragPlacement.of>['locate']>[1];

const share = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 0.999 }));
const sizes = Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 20, maximum: 300 }))).check(Schema.isMinLength(2), Schema.isMaxLength(12));
const Tree = Schema.Struct({ parents: Schema.Array(share).check(Schema.isMinLength(3), Schema.isMaxLength(10)), folders: Schema.Array(Schema.Boolean).check(Schema.isMinLength(10), Schema.isMaxLength(10)), grabbed: share, chosen: share, pinned: share, closed: share });

// --- [FIXTURES] ------------------------------------------------------------------------

const issued = Refusal.cases.Refused.make({ reason: 'Issued' });
const keys = { key: String, copy: (id: string) => `${id}*` };

const area = (over: Partial<Area>): Area => ({
    zone: 'a',
    rows: [],
    hoveredId: Option.none(),
    box: { left: 0, top: 0, right: 400, bottom: 4000 },
    rtl: false,
    line: { axis: 'block', isReversed: false },
    point: { x: 0, y: 0 },
    isUnderPointer: true,
    dragged: { id: '', rect: { left: 0, top: 0, right: 0, bottom: 0 } },
    travel: 0,
    scroll: { x: 0, y: 0 },
    extent: { x: 400, y: 4000 },
    ...over,
});

const between = (list: string, before: string | null) => Place.cases.Between.make({ list, before });
const box = (left: number, top: number, width = 100, height = 40) => ({ left, top, right: left + width, bottom: top + height });

const carry = (board: typeof DragPlacement.Board.Type, id: string) => {
    const rules = DragPlacement.of(board);
    const locate = (payload: typeof DragPlacement.Payload.Type, areas: readonly Area[]) => {
        const location = DragPlacement.locate(
            payload,
            areas.map((measured) => ({ ...measured, rules })),
        );
        return { place: Option.map(location, ({ place }) => place), refusal: Option.flatMap(location, ({ refusal }) => refusal) };
    };
    return { ...rules, locate, payload: Option.getOrThrow(rules.payload(id)) };
};

const drawn = (rows: readonly { readonly id: string; readonly rect: { readonly left: number; readonly top: number; readonly right: number; readonly bottom: number } }[]) => rows.map(({ id, rect }) => ({ id, rect: () => rect }));
const pick = <A>(items: readonly A[], at: number): A => Option.getOrThrow(Array.get(items, Math.floor(at * items.length)));

const stack = (ids: readonly string[], heights: readonly number[], gap: number) =>
    Array.mapAccum(ids, 0, (top, id, index) => {
        const bottom = top + (heights[index] ?? 0);
        return [bottom + gap, { id, rect: { left: 0, top, right: 400, bottom } }] as const;
    })[1];

const treeOf = ({ parents, folders }: typeof Tree.Type) => {
    const ids = parents.map((_, index) => `n${index}`);
    const homes = ids.map((id, index) => {
        const open = ids.slice(0, index).filter((_, at) => folders[at] === true);
        return [open[Math.floor((parents[index] ?? 0) * (open.length + 1)) - 1] ?? 'root', id] as const;
    });
    const childrenOf = (list: string) => homes.filter(([home]) => home === list).map(([, id]) => id);
    const lists: (typeof DragPlacement.Board.Type)['lists'] = Record.fromEntries(['root', ...ids.filter((_, index) => folders[index] === true)].map((list) => [list, childrenOf(list)]));
    const under = (list: string): readonly string[] => childrenOf(list).flatMap((id) => [id, ...under(id)]);
    return { ids, lists, under };
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('a list of one line', () => {
    it.prop(
        'takes a card where its upper edge has passed the middle of a row, its own gap closed, wherever the hand holds it',
        { heights: sizes, foreign: sizes, gap: Schema.Literals([0, 8, 24]), grabbed: share, isOwn: Schema.Boolean, top: Schema.Finite.check(Schema.isBetween({ minimum: -400, maximum: 4000 })), grip: share },
        ({ heights, foreign, gap, grabbed, isOwn, top, grip }) => {
            const lists = { a: heights.map((_, index) => `a${index}`), b: foreign.map((_, index) => `b${index}`) };
            const id = pick(lists.a, grabbed);
            const rows = { a: stack(lists.a, heights, gap), b: stack(lists.b, foreign, gap) }[isOwn ? 'a' : 'b'];
            const height = heights[lists.a.indexOf(id)] ?? 0;
            const { locate, payload } = carry({ lists }, id);
            const closed = stack(
                rows.map((row) => row.id).filter((other) => other !== id),
                rows.filter((row) => row.id !== id).map(({ rect }) => rect.bottom - rect.top),
                gap,
            );
            const found = locate(payload, [area({ zone: isOwn ? 'a' : 'b', rows: drawn(rows), point: { x: 200, y: top + grip * height }, dragged: { id, rect: { left: 0, top, right: 400, bottom: top + height } } })]);
            const expected = closed.find(({ rect }) => top < (rect.top + rect.bottom) / 2)?.id ?? null;
            assertNone(found.refusal);
            assertSome(found.place, between(isOwn ? 'a' : 'b', expected));
        },
    );

    it('goes on after the last row a virtual list has drawn', () => {
        const ids = Array.makeBy(1000, (index) => `r${index}`);
        const { locate, payload } = carry({ lists: { a: ['x'], b: ids } }, 'x');
        const rows = stack(ids.slice(400, 408), Array.replicate(30, 8), 0);
        assertSome(locate(payload, [area({ zone: 'b', rows: drawn(rows), point: { x: 9, y: 300 }, dragged: { id: 'x', rect: { left: 0, top: 290, right: 400, bottom: 320 } } })]).place, between('b', 'r408'));
    });
});

describe('a zone that wraps', () => {
    it.prop(
        'gives a card the cell the hand is in',
        { count: Schema.Int.check(Schema.isBetween({ minimum: 5, maximum: 24 })), columns: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 4 })), grabbed: share, over: share, x: share, y: share, rtl: Schema.Boolean },
        ({ count, columns, grabbed, over, x, y, rtl }) => {
            const ids = Array.makeBy(count, (index) => `c${index}`);
            const rows = ids.map((id, index) => {
                const column = rtl ? columns - 1 - (index % columns) : index % columns;
                const top = Math.floor(index / columns) * 60;
                return { id, rect: { left: column * 100, top, right: column * 100 + 100, bottom: top + 60 } };
            });
            const id = pick(ids, grabbed);
            const cell = pick(rows, over);
            const point = { x: cell.rect.left + x * 100, y: cell.rect.top + y * 60 };
            const { locate, payload } = carry({ lists: { a: ids } }, id);
            const { place } = locate(payload, [
                area({ rows: drawn(rows), rtl, hoveredId: Option.liftPredicate(cell.id, (hit) => hit !== id), box: { left: 0, top: 0, right: columns * 100, bottom: 600 }, point, dragged: { id, rect: { left: point.x - 50, top: point.y - 30, right: point.x + 50, bottom: point.y + 30 } } }),
            ]);
            const moved = DragPlacement.apply({ a: ids }, { payload, place: Option.getOrThrow(place), operation: 'move' }, keys);
            assert.strictEqual(moved['a']?.indexOf(id), ids.indexOf(cell.id));
        },
    );
});

describe('a tree', () => {
    const lists = { root: ['Walls', 'Doors', 'Notes'], Walls: ['Inner', 'Outer'], Doors: [] };
    const rows = stack(['Walls', 'Inner', 'Outer', 'Doors', 'Notes'], Array.replicate(30, 5), 0);
    const at = (id: string, y: number, travel: number, under: string | undefined) => {
        const { locate, payload } = carry({ lists, zones: { root: { indent: 24 } } }, id);
        return locate(payload, [area({ zone: 'root', rows: drawn(rows), hoveredId: Option.fromUndefinedOr(under), point: { x: 200, y }, travel, dragged: { id, rect: { left: 0, top: y - 15, right: 400, bottom: y + 15 } } })]);
    };

    it.each([
        { id: 'Notes', y: 92, travel: 0, under: 'Doors', place: between('root', 'Doors') },
        { id: 'Notes', y: 92, travel: 24, under: 'Doors', place: between('Walls', null) },
        { id: 'Notes', y: 92, travel: 90, under: 'Doors', place: between('Walls', null) },
        { id: 'Notes', y: 105, travel: 0, under: 'Doors', place: between('Doors', null) },
        { id: 'Outer', y: 92, travel: -24, under: 'Doors', place: between('root', 'Doors') },
        { id: 'Outer', y: 92, travel: 0, under: 'Doors', place: between('Walls', null) },
        { id: 'Inner', y: 118, travel: 0, under: 'Doors', place: between('Doors', null) },
        { id: 'Inner', y: 118, travel: -24, under: 'Doors', place: between('root', 'Notes') },
    ])('leaves $id at its depth unless the hand goes sideways: $travel px at $y', ({ id, y, travel, under, place }) => {
        assertSome(at(id, y, travel, under).place, place);
    });

    it.prop('offers each place of the tree once by key, none inside what is carried, and none that moves a pinned row', { drawnTree: Tree }, ({ drawnTree }) => {
        const { ids, lists: treeLists, under } = treeOf(drawnTree);
        const id = pick(ids, drawnTree.grabbed);
        const pinned = HashSet.fromIterable([pick(ids, drawnTree.pinned)].filter((other) => other !== id));
        const { places, payload, step } = carry({ lists: treeLists, pinned, zones: { root: { indent: 20 } } }, id);
        const gone = new Set([id, ...under(id)]);
        const keeps = (list: string, before: string | null) => {
            const landed = DragPlacement.apply(treeLists, { payload, place: between(list, before), operation: 'move' }, keys)[list];
            return (treeLists[list] ?? []).every((other, index, siblings) => !HashSet.has(pinned, other) || landed?.at(index > 0 && index === siblings.length - 1 ? -1 : index) === other);
        };
        const legal = Record.toEntries(treeLists)
            .filter(([list]) => !gone.has(list))
            .flatMap(([list, children]) => [...children.filter((child) => !gone.has(child)), null].map((before) => between(list, before)))
            .filter(({ list, before }) => keeps(list, before));
        const offered = places(payload).flat();
        const walked = Array.unfold(
            Option.fromUndefinedOr(offered[0]),
            Option.map((place) => [place, Option.liftPredicate(step(payload, place, 'next'), (next) => !Equal.equals(next, place))] as const),
        );
        assert.sameDeepMembers([...offered], legal);
        assert.deepStrictEqual(walked, [...offered]);
    });

    it('goes one level in and out by a step, as a menu asks for it', () => {
        const { step, payload } = carry({ lists, zones: { root: { indent: 24 } } }, 'Notes');
        assert.deepStrictEqual(step(payload, between('root', null), 'indent'), between('Doors', null));
        assert.deepStrictEqual(step(payload, between('Doors', null), 'outdent'), between('root', null));
        assert.deepStrictEqual(step(payload, between('Walls', 'Outer'), 'outdent'), between('root', 'Doors'));
        assert.deepStrictEqual(step(payload, between('root', 'Walls'), 'indent'), between('root', 'Walls'));
    });
});

describe('a board', () => {
    const lists = { board: ['Draft', 'Review'], Draft: ['Plan', 'Section'], Review: ['Roof'] };
    const types = { Draft: 'column', Review: 'column', Plan: 'card', Section: 'card', Roof: 'card' };
    const zones = { board: { accept: ['column'] }, Draft: { accept: ['card'] }, Review: { accept: ['card', 'image/*'], capacity: 2 } };

    it('offers cards the columns, columns the board, and neither the other by key', () => {
        const card = carry({ lists, types, zones }, 'Plan');
        const column = carry({ lists, types, zones }, 'Draft');
        assert.deepStrictEqual(card.places(card.payload), [
            [between('Draft', 'Section'), between('Draft', null)],
            [between('Review', 'Roof'), between('Review', null)],
        ]);
        assert.deepStrictEqual(column.places(column.payload), [[between('board', 'Review'), between('board', null)]]);
    });

    it('says why it refuses: a type, a full list, its own inside, a reason of the caller for one place', () => {
        const { payload, refusal } = carry({ lists, types, zones, selected: HashSet.make('Plan', 'Section') }, 'Plan');
        const roof = carry({ lists, types, zones, refused: [{ place: between('Draft', 'Section'), refusal: issued }] }, 'Roof');
        const { payload: column, refusal: inside } = carry({ lists, types }, 'Draft');
        assertSome(refusal(payload, between('board', null)), Refusal.cases.Type.make({}));
        assertSome(refusal(payload, between('Review', null)), Refusal.cases.Full.make({ capacity: 2 }));
        assertNone(refusal(payload, between('Draft', null)));
        assertSome(roof.refusal(roof.payload, between('Draft', 'Section')), issued);
        assert.deepStrictEqual(roof.places(roof.payload)[0], [between('Draft', 'Plan'), between('Draft', null)]);
        assertSome(inside(column, between('Draft', null)), Refusal.cases.Inside.make({}));
    });

    it('ends its search where a list and an item share an id', () => {
        const { payload, places } = carry({ lists: { board: ['1', '2'], 1: ['2'], 2: ['1'] } }, '1');
        assert.deepStrictEqual(payload.ids, ['1']);
        assert.isArray(places(payload));
    });

    it.prop(
        'moves, copies and leaves alone',
        { lists: Schema.Array(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 5 }))).check(Schema.isMinLength(2), Schema.isMaxLength(4)), chosen: Schema.Array(share).check(Schema.isMinLength(1), Schema.isMaxLength(4)), at: share, isCopy: Schema.Boolean },
        ({ lists: counts, chosen, at, isCopy }) => {
            const boardLists = Record.fromEntries(counts.map((count, list) => [`l${list}`, Array.makeBy(count, (index) => `l${list}-${index}`)] as const));
            const all = Record.values(boardLists).flat();
            const selected = HashSet.fromIterable(chosen.map((share_) => pick(all, share_)));
            const [first = ''] = selected;
            const { payload, places } = carry({ lists: boardLists, selected }, first);
            const operation = isCopy ? 'copy' : 'move';
            const place = pick(places(payload, operation).flat(), at);
            const next = DragPlacement.apply(boardLists, { payload, place, operation }, keys);
            const arrived = payload.ids.map((id) => (isCopy ? `${id}*` : id));
            const list = Place.guards.Between(place) ? (next[place.list] ?? []) : [];
            const stale = DragPlacement.apply(boardLists, { payload, place: between('l0', 'gone'), operation }, keys);
            const { position, count } = Option.getOrThrow(DragPlacement.position(boardLists, { payload, place, operation }));
            assert.sameMembers(Record.values(next).flat(), isCopy ? [...all, ...arrived] : all);
            assert.deepStrictEqual(list.slice(position - 1, position - 1 + arrived.length), arrived);
            assert.strictEqual(count, list.length);
            assert.strictEqual(list[position - 1 + arrived.length] ?? null, Place.guards.Between(place) ? place.before : null);
            assert.deepStrictEqual(stale, boardLists);
        },
    );
});

describe('a surface', () => {
    const { locate, payload } = carry({ lists: {}, types: { Note: 'card', Out: 'port', In: 'port' }, zones: { canvas: { accept: ['card', 'port'], surface: { grid: { x: 20, y: 20 }, bounds: { left: 0, top: 0, right: 300, bottom: 300 } }, onto: ['port'] }, bin: {} } }, 'Note');

    it.each([
        { left: 47, top: 11, under: undefined, place: Place.cases.At.make({ id: 'canvas', x: 40, y: 80 }) },
        { left: -30, top: 400, under: undefined, place: Place.cases.At.make({ id: 'canvas', x: 0, y: 300 }) },
        { left: 47, top: 11, under: 'In', place: Place.cases.On.make({ id: 'In', side: 'center' }) },
    ])('puts the corner of a card on its grid, scrolled and held at any spot, or lands it on a port: $left, $top, $under', ({ left, top, under, place }) => {
        assertSome(locate(payload, [area({ zone: 'canvas', hoveredId: Option.fromUndefinedOr(under), point: { x: left + 90, y: top + 10 }, dragged: { id: 'Note', rect: box(left, top) }, scroll: { x: 0, y: 60 } })]).place, place);
    });

    it('takes the nearest offered side of a pane, and its middle', () => {
        const pane = carry({ lists: { tabs: ['Plan'] }, zones: { pane: { sides: ['center', 'inline-start', 'inline-end', 'top', 'bottom'] } } }, 'Plan');
        const sideAt = (x: number, y: number, rtl = false) =>
            pane.locate(pane.payload, [area({ zone: 'pane', box: { left: 0, top: 0, right: 200, bottom: 200 }, point: { x, y }, rtl })]).place.pipe(
                Option.filter(Place.guards.On),
                Option.map(({ side }) => side),
            );
        assert.deepStrictEqual([sideAt(20, 100), sideAt(20, 100, true), sideAt(100, 190), sideAt(100, 100)].map(Option.getOrUndefined), ['inline-start', 'inline-end', 'bottom', 'center']);
    });

    it('asks the zone further out where the inner one refuses', () => {
        const nested = carry({ lists: { a: ['x'], inner: ['i'], outer: ['o'] }, refused: [between('inner', 'i'), between('inner', null)].map((place) => ({ place, refusal: issued })) }, 'x');
        const dragged = { id: 'x', rect: { left: 0, top: 0, right: 10, bottom: 10 } };
        assert.deepStrictEqual(nested.locate(nested.payload, [area({ zone: 'inner', dragged }), area({ zone: 'outer', dragged })]), { place: Option.some(between('outer', null)), refusal: Option.none() });
        assertSome(nested.locate(nested.payload, [area({ zone: 'inner', dragged })]).refusal, issued);
    });
});

describe('drawn boards', () => {
    const files = { lists: { files: ['Plans', 'a.pdf', 'Old'], Plans: [], Old: [] }, types: { Plans: 'folder', Old: 'folder', 'a.pdf': 'file' }, zones: { files: { onto: ['folder'] }, Plans: { accept: ['file'] } } };
    const strip = { lists: { a: ['x'], strip: ['only'] } };
    const only = [{ id: 'only', rect: () => box(100, 0) }];

    it.each([
        {
            name: 'a folder of files takes a file',
            board: files,
            id: 'a.pdf',
            areas: [area({ zone: 'files', rows: drawn(stack(['Plans', 'a.pdf', 'Old'], [40, 40, 40], 0)), hoveredId: Option.some('Plans'), point: { x: 9, y: 20 }, dragged: { id: 'a.pdf', rect: box(0, 0) } })],
            place: Place.cases.On.make({ id: 'Plans', side: 'center' }),
            refusal: Option.none(),
        },
        {
            name: 'and says of a folder that it does not',
            board: files,
            id: 'Old',
            areas: [area({ zone: 'files', rows: drawn(stack(['Plans', 'a.pdf', 'Old'], [40, 40, 40], 0)), hoveredId: Option.some('Plans'), point: { x: 9, y: 20 }, dragged: { id: 'Old', rect: box(0, 0) } })],
            place: Place.cases.On.make({ id: 'Plans', side: 'center' }),
            refusal: Option.some(Refusal.cases.Type.make({})),
        },
        {
            name: 'a refused place names the row under the hand',
            board: { lists: { a: ['x'], tabs: ['Plan', 'Roof'] }, zones: { tabs: { accept: ['tab'] } } },
            id: 'x',
            areas: [area({ zone: 'tabs', rows: drawn(stack(['Plan', 'Roof'], [40, 40], 0)), hoveredId: Option.some('Roof'), point: { x: 9, y: 60 }, dragged: { id: 'x', rect: box(0, 40) } })],
            place: Place.cases.On.make({ id: 'Roof', side: 'center' }),
            refusal: Option.some(Refusal.cases.Type.make({})),
        },
        {
            name: 'a list beside the hand goes before the open space around it',
            board: { lists: { a: ['x', 'y'] }, zones: { away: {} } },
            id: 'x',
            areas: [area({ zone: 'away' }), area({ isUnderPointer: false, rows: drawn(stack(['x', 'y'], [40, 40], 0)), dragged: { id: 'x', rect: box(-10, 60) } })],
            place: between('a', null),
            refusal: Option.none(),
        },
        { name: 'but not before a list the hand is in', board: { lists: { a: ['x', 'y'], b: [] } }, id: 'x', areas: [area({ zone: 'b' }), area({ isUnderPointer: false, rows: drawn(stack(['x', 'y'], [40, 40], 0)), dragged: { id: 'x', rect: box(-10, 60) } })], place: between('b', null), refusal: Option.none() },
        { name: 'one card in a row has a place before it', board: strip, id: 'x', areas: [area({ zone: 'strip', line: { axis: 'inline', isReversed: false }, rows: only, dragged: { id: 'x', rect: box(140, 0) } })], place: between('strip', 'only'), refusal: Option.none() },
        { name: 'and one after it', board: strip, id: 'x', areas: [area({ zone: 'strip', line: { axis: 'inline', isReversed: false }, rows: only, dragged: { id: 'x', rect: box(160, 0) } })], place: between('strip', null), refusal: Option.none() },
        { name: 'which change sides in a row that runs back', board: strip, id: 'x', areas: [area({ zone: 'strip', line: { axis: 'inline', isReversed: true }, rows: only, dragged: { id: 'x', rect: box(-10, 0) } })], place: between('strip', null), refusal: Option.none() },
        {
            name: 'a card of another board meets a row of its own name',
            board: { lists: { b: ['x', 'y'] }, types: { x: 'card' }, zones: { b: { accept: ['card'] } } },
            id: 'x',
            sender: { from: 'elsewhere' },
            areas: [area({ zone: 'b', rows: drawn(stack(['x', 'y'], [40, 40], 0)), dragged: { id: 'x', rect: box(0, 10) } })],
            place: between('b', 'x'),
            refusal: Option.none(),
        },
        {
            name: 'and none in a list that names no type',
            board: { lists: { b: ['x', 'y'] } },
            id: 'x',
            sender: { from: 'elsewhere' },
            areas: [area({ zone: 'b', rows: drawn(stack(['x', 'y'], [40, 40], 0)), dragged: { id: 'x', rect: box(0, 10) } })],
            place: between('b', 'x'),
            refusal: Option.some(Refusal.cases.Type.make({})),
        },
        {
            name: 'a week of seven days counts days and quarters',
            board: { lists: {}, zones: { week: { surface: { parts: { x: 7, y: 96 } } } } },
            id: 'x',
            areas: [area({ zone: 'week', extent: { x: 700, y: 960 }, scroll: { x: 0, y: 480 }, dragged: { id: 'x', rect: box(188, 22) } })],
            place: Place.cases.At.make({ id: 'week', x: 2, y: 50 }),
            refusal: Option.none(),
        },
        { name: 'and ends with its last', board: { lists: {}, zones: { week: { surface: { parts: { x: 7, y: 96 } } } } }, id: 'x', areas: [area({ zone: 'week', extent: { x: 700, y: 960 }, dragged: { id: 'x', rect: box(690, -40) } })], place: Place.cases.At.make({ id: 'week', x: 6, y: 0 }), refusal: Option.none() },
    ])('$name', ({ board, id, areas, place, refusal, sender }) => {
        const { locate, payload } = carry(board, id);
        assert.deepStrictEqual(locate({ ...payload, ...sender }, areas), { place: Option.some(place), refusal });
    });

    it('lifts what may leave, holds the card under the hand, and lets go of what is deleted', () => {
        const lists = { palette: ['text', 'image'], page: ['title', 'body', 'note'], locked: ['key'] };
        const { payload, operations } = carry({ lists, zones: { palette: { operations: ['copy'] } } }, 'image');
        const rows = { lists, zones: { locked: { operations: [] } }, still: HashSet.make('body'), pinned: HashSet.make('title'), selected: HashSet.make('title', 'body', 'note', 'text') };
        const selection = carry(rows, 'note');
        const later = DragPlacement.of({ lists: { ...lists, page: ['title', 'body'] } });
        assert.deepStrictEqual(operations(payload), ['copy']);
        assert.deepStrictEqual([selection.payload.ids, selection.payload.activeId], [['text', 'note'], 'note']);
        assert.deepStrictEqual(
            ['title', 'body', 'key'].map((id) => Option.isNone(DragPlacement.of(rows).payload(id))),
            [true, true, true],
        );
        assert.deepStrictEqual(
            Option.map(later.retain(selection.payload), ({ ids, activeId }) => [ids, activeId]),
            Option.some([['text'], 'text']),
        );
        assertNone(later.retain({ ...selection.payload, ids: ['note'] }));
        assertSome(later.retain({ ...selection.payload, ids: ['new'], from: null }), { ...selection.payload, ids: ['new'], from: null });
    });
});
