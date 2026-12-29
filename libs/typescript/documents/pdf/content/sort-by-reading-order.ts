import { BidiLevels } from '@rasm/typesetting/text/bidi-levels';
import { TextDirection } from '@rasm/typesetting/text/direction';
import type { Box } from '@rasm/vector/primitives/box';
import { Array, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sortByReadingOrder = <A>(items: readonly A[], { bounds, text, direction = BidiLevels.of(items.map(text).join(' ')).base() }: { readonly bounds: (item: A) => Box; readonly text: (item: A) => string; readonly direction?: TextDirection }): readonly A[] => {
    const positioned = items.map((item) => ({ item, box: bounds(item) }));
    const cut = (group: typeof positioned): typeof positioned => {
        const bands = (axis: 'X' | 'Y') => {
            const sorted = group.toSorted((left, right) => left.box[`min${axis}`] - right.box[`min${axis}`]);
            const [, splits] = Array.mapAccum(sorted, -Infinity, (end, { box }, index) => [Math.max(end, box[`max${axis}`]), box[`min${axis}`] > end ? index : undefined] as const);
            const starts = splits.filter((index) => index !== undefined);
            return starts.map((start, index) => sorted.slice(start, starts[index + 1]));
        };
        const rows = bands('Y');
        const parts = rows.length > 1 ? rows : TextDirection.reorder(direction, bands('X'));
        return parts.length > 1 ? parts.flatMap(cut) : group;
    };
    return cut(positioned).map(Struct.get('item'));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sortByReadingOrder };
