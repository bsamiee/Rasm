import { Array, Number, Option, Order } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const axes = { inline: { start: 'left', end: 'right', low: 'top', high: 'bottom', sameRow: true }, block: { start: 'top', end: 'bottom', low: 'left', high: 'right', sameRow: false } } as const;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const overlap = (one: Rect, other: Rect, low: 'left' | 'top', high: 'right' | 'bottom'): number => {
    const smaller = Number.min(one[high] - one[low], other[high] - other[low]);
    return smaller > 0 ? Number.max(0, Number.min(one[high], other[high]) - Number.max(one[low], other[low])) / smaller : 0;
};

const sameRow = (one: Rect, other: Rect): boolean => overlap(one, other, 'top', 'bottom') >= 0.5;

const nearest = (rects: readonly Rect[], distance: (rect: Rect) => number): Option.Option<number> => {
    const reached = rects.map((rect, index) => ({ index, away: distance(rect) })).filter(({ away }) => away < Infinity);
    const closest = Order.mapInput(Number.Order, ({ away }: (typeof reached)[number]) => away);
    return Array.match(reached, { onEmpty: Option.none, onNonEmpty: (found) => Option.some(Array.min(found, closest).index) });
};

const listEnd =
    (end: 'start' | 'end') =>
    ({ rects }: Search): Option.Option<number> =>
        Option.liftPredicate(end === 'start' ? 0 : rects.length - 1, (index) => index in rects);

const Rects = {
    sameRow,
    crosses: (one: Rect, other: Rect): boolean => Math.round(one.left) < other.right && Math.round(one.right) > other.left && Math.round(one.top) < other.bottom && Math.round(one.bottom) > other.top,
    toward:
        (axis: keyof typeof axes, sign: 1 | -1, laps = 0) =>
        ({ rects, origin, box }: Search): Option.Option<number> => {
            const { start, end, low, high, sameRow: inRow } = axes[axis];
            const size = origin[high] - origin[low];
            const edge = (sign > 0 ? origin[end] : origin[start]) - sign * laps * (box[end] - box[start] + size);
            return nearest(rects, (rect) => {
                const gap = sign * ((sign > 0 ? rect[start] : rect[end]) - edge);
                const apart = Number.max(0, Number.max(rect[low] - origin[high], origin[low] - rect[high]));
                const beside = overlap(rect, origin, low, high);
                const behind = gap < Number.min(origin[end] - origin[start], rect[end] - rect[start]) / -2;
                return behind || (inRow && beside < 0.5) ? Infinity : Math.hypot(Number.max(0, gap), apart) + apart * 2 - beside * 5;
            });
        },
    listEnd,
    rowEnd: (end: 'start' | 'end') => (search: Search) => {
        const { rects, origin, rtl } = search;
        const row = rects.filter((rect) => sameRow(rect, origin));
        const outward = (rect: Rect) => ((end === 'start') === rtl ? -rect.right : rect.left);
        return row.length < 2 ? listEnd(end)(search) : nearest(rects, (rect) => (sameRow(rect, origin) ? outward(rect) : Infinity));
    },
    page:
        (sign: 1 | -1) =>
        ({ rects, origin, box }: Search): Option.Option<number> =>
            nearest(rects, (rect) => {
                const height = box.bottom - box.top;
                const gap = sign * (rect.top - origin.top);
                return gap <= 0 || gap > height ? Infinity : height - gap + Math.abs(rect.left - origin.left) * 2;
            }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rects };
