import type { ChannelField } from '@tanstack/charts/types';

// --- [OPERATIONS] ----------------------------------------------------------------------

const series = <Row extends object, const Column extends ChannelField<Row, number | null | undefined>>(rows: Iterable<Row>, columns: Iterable<Column>) => {
    const fields = Array.from(columns);
    return Iterator.from(rows)
        .flatMap((row) => fields.map((column): Omit<Row, 'series' | 'value'> & { [Key in Column]: { readonly series: Key; readonly value: Row[Key] } }[Column] => ({ ...row, series: column, value: row[column] })))
        .toArray();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { series };
