import type { ChannelField } from '@tanstack/charts/types';

// --- [OPERATIONS] ----------------------------------------------------------------------

const series = <Row extends object, const Column extends ChannelField<Row, number | null | undefined>>(rows: Iterable<Row>, columns: readonly Column[]) =>
    Array.from(rows).flatMap((row) => columns.map((column): Omit<Row, 'series' | 'value'> & { readonly series: Column; readonly value: Row[Column] } => ({ ...row, series: column, value: row[column] })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { series };
