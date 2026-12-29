import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { TextDirection } from '@rasm/typesetting/text/direction';
import type { Box } from '@rasm/vector/primitives/box';
import { Array, Order, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const groupByBand = <A>(items: readonly A[], extent: (item: A) => { readonly start: number; readonly end: number }): readonly (readonly A[])[] => {
    const [, entries] = Array.mapAccum(
        Array.sortWith(
            items.map((item) => ({ item, ...extent(item) })),
            Struct.get('start'),
            Order.Number,
        ),
        { end: -Infinity, band: 0 },
        (state, { item, start, end }) => {
            const band = start > state.end ? state.band + 1 : state.band;
            return [
                { end: Math.max(state.end, end), band },
                { item, band },
            ] as const;
        },
    );
    return Array.isReadonlyArrayNonEmpty(entries) ? Array.groupWith(entries, (next, head) => next.band === head.band).map(Array.map(Struct.get('item'))) : [];
};

const cut = <A>(items: readonly A[], bounds: (item: A) => Box, direction: TextDirection): readonly A[] => {
    const rows = groupByBand(items, (item) => {
        const { minY, maxY } = bounds(item);
        return { start: minY, end: maxY };
    });
    const parts =
        rows.length > 1
            ? rows
            : TextDirection.reorder(
                  direction,
                  groupByBand(items, (item) => {
                      const { minX, maxX } = bounds(item);
                      return { start: minX, end: maxX };
                  }),
              );
    return parts.length > 1 ? parts.flatMap((part) => cut(part, bounds, direction)) : items;
};

const sortByReadingOrder = <A>(items: readonly A[], { bounds, text, direction = BidiLevels.of(items.map(text).join(' ')).base() }: { readonly bounds: (item: A) => Box; readonly text: (item: A) => string; readonly direction?: TextDirection }): readonly A[] => cut(items, bounds, direction);

// --- [EXPORTS] -------------------------------------------------------------------------

export { sortByReadingOrder };
