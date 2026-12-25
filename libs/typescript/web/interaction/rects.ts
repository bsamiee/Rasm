import { Array, Number, Option, Order, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const sides = { inline: ['left', 'right'], block: ['top', 'bottom'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Rect {
    readonly left: number;
    readonly top: number;
    readonly right: number;
    readonly bottom: number;
}

interface Search {
    readonly rects: readonly Rect[];
    readonly origin: Rect;
    readonly box: Rect;
    readonly rtl: boolean;
}

interface Extent {
    readonly near: number;
    readonly far: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const extentOf = (rect: Rect, axis: keyof typeof sides, sign: 1 | -1 = 1): Extent => {
    const [start, end] = sides[axis];
    return sign > 0 ? { near: rect[start], far: rect[end] } : { near: -rect[end], far: -rect[start] };
};

const half = (one: Extent, other: Extent): number => Number.min(one.far - one.near, other.far - other.near) / 2;

const follows = (one: Extent, other: Extent): boolean => one.near - other.far >= -half(one, other);

const apart = (one: Extent, other: Extent): number => Number.max(one.near, other.near) - Number.min(one.far, other.far);

const sameRow = (one: Rect, other: Rect): boolean => {
    const here = extentOf(one, 'block');
    const there = extentOf(other, 'block');
    return apart(here, there) < -half(here, there);
};

const least = <A>(places: readonly A[], ...measures: readonly ((place: A) => number)[]): Option.Option<A> => Option.map(Option.liftPredicate(places, Array.isReadonlyArrayNonEmpty), Array.min(Order.combineAll(measures.map((measure) => Order.mapInput(Number.Order, measure)))));

const listEnd =
    (end: 'start' | 'end') =>
    ({ rects }: Search): Option.Option<number> =>
        Option.liftPredicate(end === 'start' ? 0 : rects.length - 1, (index) => index in rects);

const toward =
    (axis: keyof typeof sides, sign: 1 | -1, around = false) =>
    ({ rects, origin }: Search): Option.Option<number> => {
        const across = axis === 'block' ? 'inline' : 'block';
        const from = extentOf(origin, axis, sign);
        const ahead = rects.flatMap((rect, index) => {
            const along = extentOf(rect, axis, sign);
            return (around || follows(along, from)) && (axis === 'block' || sameRow(rect, origin)) ? [{ index, along, aside: apart(extentOf(rect, across), extentOf(origin, across)) }] : [];
        });
        return least(ahead, ({ along }) => along.far).pipe(
            Option.flatMap((first) =>
                least(
                    ahead.filter((place) => place === first || !follows(place.along, first.along)),
                    ({ aside }) => aside,
                    ({ along }) => along.near,
                ),
            ),
            Option.map(({ index }) => index),
        );
    };

const Rects = {
    sameRow,
    crosses: (one: Rect, other: Rect): boolean => Math.round(one.left) < other.right && Math.round(one.right) > other.left && Math.round(one.top) < other.bottom && Math.round(one.bottom) > other.top,
    meet: Struct.makeReducer<Rect>({ left: Number.ReducerMax, top: Number.ReducerMax, right: Number.ReducerMin, bottom: Number.ReducerMin }).combineAll,
    toward,
    listEnd,
    rowEnd: (end: 'start' | 'end') => (search: Search) => {
        const { rects, origin, rtl } = search;
        const isColumn = !Array.zip(rects, rects.slice(1)).some(([one, next]) => sameRow(one, next));
        const row = rects.flatMap((rect, index) => (sameRow(rect, origin) ? [{ index, outward: (end === 'start') === rtl ? -rect.right : rect.left }] : []));
        return isColumn
            ? listEnd(end)(search)
            : Option.map(
                  least(row, ({ outward }) => outward),
                  ({ index }) => index,
              );
    },
    page: (sign: 1 | -1) => (search: Search) => {
        const { rects, origin, box } = search;
        const within = rects.map((rect, index) => ({ index, rect, aside: apart(extentOf(rect, 'inline'), extentOf(origin, 'inline')), along: sign * (rect.top - origin.top) })).filter(({ rect, along }) => along > 0 && along <= box.bottom - box.top && !sameRow(rect, origin));
        return least(within, ({ along }) => -along).pipe(
            Option.flatMap((last) =>
                least(
                    within.filter(({ rect }) => sameRow(rect, last.rect)),
                    ({ aside }) => aside,
                ),
            ),
            Option.map(({ index }) => index),
            Option.orElse(() => toward('block', sign)(search)),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rects };
