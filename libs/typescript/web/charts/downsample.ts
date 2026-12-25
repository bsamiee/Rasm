import { select } from '@tanstack/charts/transform/select';
import { Array, Number, Predicate, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const extremes = ({ values, indexes }: { readonly values: readonly (number | null | undefined)[]; readonly indexes: readonly number[] }): readonly number[] => {
    const [held, gaps] = Array.partition(indexes, (index, at) => Result.fromNullishOr(values[at], () => index).pipe(Result.map((value) => ({ index, value }))));
    const ordered = Array.sortWith(held, ({ value }) => value, Number.Order);
    return [indexes[0], ordered[0]?.index, gaps[0], ordered.at(-1)?.index, indexes.at(-1)].filter(Predicate.isNotUndefined);
};

const downsample = <Row>(rows: readonly Row[], { x, y, series = () => '', columns }: { readonly x: (row: Row) => number; readonly y: (row: Row) => number | null | undefined; readonly series?: (row: Row) => string; readonly columns: number }): readonly Row[] => {
    const spans = new Map(
        Object.entries(Array.groupBy(rows, series)).map(([name, line]) => {
            const start = x(Array.headNonEmpty(line));
            return [name, { start, width: (x(Array.lastNonEmpty(line)) - start) / columns, whole: line.length <= 4 * columns }] as const;
        }),
    );
    return select(rows, {
        by: {
            line: series,
            column: (row: Row, { index }: { readonly index: number }) => {
                const { start = 0, width = 1, whole = true } = spans.get(series(row)) ?? {};
                return whole ? index : Math.min(columns - 1, Math.floor((x(row) - start) / width));
            },
        },
        value: y,
        select: extremes,
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { downsample };
