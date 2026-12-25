import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { TextDirection } from '@rasm/typesetting/text/direction';
import type { Box } from '@rasm/vector/primitives/box';
import { Array, Option, Order, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const groupByBand = <A>(items: readonly A[], extent: (item: A) => { readonly start: number; readonly end: number }): readonly (readonly A[])[] => {
    const [, entries] = Array.mapAccum(
        Array.sortWith(items, (item) => extent(item).start, Order.Number),
        { end: -Infinity, band: 0 },
        (state, item) => {
            const { start, end } = extent(item);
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
    const columns = groupByBand(items, (item) => {
        const { minX, maxX } = bounds(item);
        return { start: minX, end: maxX };
    });
    return Option.match(
        Array.findFirst([rows, TextDirection.reorder(direction, columns)], (parts) => parts.length > 1),
        { onNone: () => items, onSome: (parts) => parts.flatMap((part) => cut(part, bounds, direction)) },
    );
};

const sortByReadingOrder = <A>(items: readonly A[], { bounds, text, direction = BidiLevels.of(items.map(text).join(' ')).base() }: { readonly bounds: (item: A) => Box; readonly text: (item: A) => string; readonly direction?: TextDirection }): readonly A[] => cut(items, bounds, direction);

// --- [EXPORTS] -------------------------------------------------------------------------

export { sortByReadingOrder };
