import type { TransformField } from '@tanstack/charts/transform';
import { ascending, bisector, descending, maxIndex, minIndex } from 'd3-array';
import { Array, Function, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const extremes: readonly ((levels: readonly number[]) => number)[] = [minIndex, maxIndex, (levels) => levels.findIndex(Number.isNaN)];

const readerOf = <Row>(channel: keyof Row | ((row: Row) => unknown)) => (Predicate.isFunction(channel) ? channel : (row: Row) => row[channel]);

const finiteOrNaN = (value: unknown) => (Predicate.isNumber(value) && Number.isFinite(value) ? value : Number.NaN);

const downsample = <Row>(
    rows: readonly Row[],
    {
        x,
        y,
        series = Function.constant(undefined),
        columns,
        limit = Number.POSITIVE_INFINITY,
        window,
        neighbors = 1,
    }: {
        readonly x: TransformField<Row, number | Date> | ((row: Row) => number | Date);
        readonly y: Array.NonEmptyReadonlyArray<TransformField<Row, number> | ((row: Row) => number | null | undefined)> | TransformField<Row, number> | ((row: Row) => number | null | undefined);
        readonly series?: TransformField<Row, string | number> | ((row: Row) => unknown);
        readonly columns: number;
        readonly limit?: number;
        readonly window?: readonly [number | Date, number | Date];
        readonly neighbors?: number;
    },
): readonly Row[] => {
    const readers = Array.ensure(y).map((channel) => readerOf<Row>(channel));
    const lines = [...Map.groupBy(rows, readerOf<Row>(series)).values()];
    const rowsPerBucket = 2 + extremes.length * readers.length;
    const bucketCount = Math.max(1, Math.floor(Math.min(columns, (limit / lines.length - 2 * neighbors) / rowsPerBucket)));
    const keepExtremes = (bucket: readonly Row[]) => {
        const kept = new Set([0, bucket.length - 1, ...readers.map((read) => bucket.map((row) => finiteOrNaN(read(row)))).flatMap((levels) => extremes.map((extreme) => extreme(levels)))]);
        return bucket.filter((_row, index) => kept.has(index));
    };
    return lines.flatMap((line) => {
        const at = line.map((row) => Number(readerOf<Row>(x)(row)));
        const [first = 0, last = 0] = [at[0], at.at(-1)];
        const order = last < first ? descending : ascending;
        const [from = first, to = last] = window?.map(Number).toSorted(order) ?? [];
        const { left, right } = bisector(order);
        const start = left(at, from);
        const end = right(at, to);
        const inside = line.slice(start, end);
        const shown = inside.length <= bucketCount * rowsPerBucket ? inside : [...Map.groupBy(inside, (_row, index) => Math.min(bucketCount - 1, Math.floor((((at[start + index] ?? to) - from) * bucketCount) / (to - from)))).values()].flatMap(keepExtremes);
        return [...line.slice(Math.max(0, start - neighbors), start), ...shown, ...line.slice(end, end + neighbors)];
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { downsample };
