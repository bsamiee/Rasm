import { Array, Number, Option, Order, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const sides = { inline: ['left', 'right'], block: ['top', 'bottom'] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Box = Pick<DOMRectReadOnly, (typeof sides)[keyof typeof sides][number]>;

interface Search {
    readonly boxes: readonly Box[];
    readonly origin: Box;
    readonly view?: Box;
    readonly rtl?: boolean;
    readonly wrap?: boolean;
}

interface Extent {
    readonly near: number;
    readonly far: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const extentOf = (box: Box, axis: keyof typeof sides, sign: 1 | -1 = 1): Extent => {
    const [start, end] = sides[axis];
    return sign > 0 ? { near: box[start], far: box[end] } : { near: -box[end], far: -box[start] };
};

const half = (one: Extent, other: Extent): number => Number.min(one.far - one.near, other.far - other.near) / 2;

const follows = (one: Extent, other: Extent): boolean => one.near - other.far >= -half(one, other);

const gapBetween = (one: Extent, other: Extent): number => Number.max(one.near, other.near) - Number.min(one.far, other.far);

const isSameRow = (one: Box, other: Box): boolean => {
    const here = extentOf(one, 'block');
    const there = extentOf(other, 'block');
    return gapBetween(here, there) < -half(here, there);
};

const least = <A>(places: readonly A[], ...measures: readonly ((place: A) => number)[]): Option.Option<A> => Option.map(Option.liftPredicate(places, Array.isReadonlyArrayNonEmpty), Array.min(Order.combineAll(measures.map((measure) => Order.mapInput(Number.Order, measure)))));

const findListEnd =
    (end: 'start' | 'end') =>
    ({ boxes }: Search): Option.Option<number> =>
        Option.liftPredicate(end === 'start' ? 0 : boxes.length - 1, (index) => index in boxes);

const findToward =
    (axis: keyof typeof sides, sign: 1 | -1) =>
    ({ boxes, origin, wrap = false }: Search): Option.Option<number> => {
        const crossAxis = axis === 'block' ? 'inline' : 'block';
        const from = extentOf(origin, axis, sign);
        const places = boxes.flatMap((box, index) => (axis === 'block' || isSameRow(box, origin) ? [{ index, extent: extentOf(box, axis, sign), crossGap: gapBetween(extentOf(box, crossAxis), extentOf(origin, crossAxis)) }] : []));
        const nearest = (ahead: typeof places) =>
            Option.flatMap(
                least(ahead, ({ extent }) => extent.far),
                (first) =>
                    least(
                        ahead.filter((place) => place === first || !follows(place.extent, first.extent)),
                        ({ crossGap }) => crossGap,
                        ({ extent }) => extent.near,
                    ),
            );
        return nearest(places.filter(({ extent }) => follows(extent, from))).pipe(
            Option.orElse(() => (wrap ? nearest(places) : Option.none())),
            Option.map(({ index }) => index),
        );
    };

const Box = {
    Axis: Schema.Literals(Struct.keys(sides)),
    sides,
    extentOf,
    least,
    isSameRow,
    intersects: (one: Box, other: Box): boolean => Math.round(one.left) < other.right && Math.round(one.right) > other.left && Math.round(one.top) < other.bottom && Math.round(one.bottom) > other.top,
    intersect: Struct.makeReducer<Box>({ left: Number.ReducerMax, top: Number.ReducerMax, right: Number.ReducerMin, bottom: Number.ReducerMin }).combineAll,
    findToward,
    findListEnd,
    findRowEnd: (end: 'start' | 'end') => (search: Search) => {
        const { boxes, origin, rtl = false } = search;
        const isColumn = !boxes.some((box, index) => {
            const next = boxes[index + 1];
            return next !== undefined && isSameRow(box, next);
        });
        const row = boxes.flatMap((box, index) => (isSameRow(box, origin) ? [{ index, outward: (end === 'start') === rtl ? -box.right : box.left }] : []));
        return isColumn
            ? findListEnd(end)(search)
            : Option.map(
                  least(row, ({ outward }) => outward),
                  ({ index }) => index,
              );
    },
    findPage: (sign: 1 | -1) => (search: Search) => {
        const { boxes, origin, view = origin } = search;
        const candidates = boxes.map((box, index) => ({ index, box, crossGap: gapBetween(extentOf(box, 'inline'), extentOf(origin, 'inline')), distance: sign * (box.top - origin.top) })).filter(({ box, distance }) => distance > 0 && distance <= view.bottom - view.top && !isSameRow(box, origin));
        return least(candidates, ({ distance }) => -distance).pipe(
            Option.flatMap((last) =>
                least(
                    candidates.filter(({ box }) => isSameRow(box, last.box)),
                    ({ crossGap }) => crossGap,
                ),
            ),
            Option.map(({ index }) => index),
            Option.orElse(() => findToward('block', sign)({ ...search, wrap: false })),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Box };
