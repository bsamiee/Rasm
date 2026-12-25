import { type PieDatum, type PieOptions, pie } from '@tanstack/charts/polar';
import { Array, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pieSlices = <Row extends object>(rows: Iterable<Row>, { value, ...options }: PieOptions<NoInfer<Row>>): readonly PieDatum<Row>[] => {
    const data = Array.fromIterable(rows);
    const amounts = data.map((row, index): unknown => (Predicate.isFunction(value) ? value(row, { index, data }) : row[value])).map((amount) => (Predicate.isNumber(amount) ? amount : Number.NaN));
    const slices = pie(data, { ...options, value: (_row, { index }) => Math.max(0, amounts[index] ?? Number.NaN) });
    return slices.some(({ value: size }) => size > 0) ? slices.map((slice) => ({ ...slice, value: amounts[slice.sourceIndexes[0] ?? 0] ?? 0 })) : [];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { pieSlices };
