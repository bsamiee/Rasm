import { type PieDatum, type PieOptions, pie } from '@tanstack/charts/polar';
import { Array } from 'effect';
import { Parts } from '#/scene/parts';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pieSlices = <Row extends object>(rows: Iterable<Row>, { value, ...options }: PieOptions<NoInfer<Row>>): readonly PieDatum<Row>[] => {
    const data = Array.fromIterable(rows);
    const parts = Parts.amounts(data, value);
    const slices = pie(data, { ...options, value: (_row, { index }) => parts[index]?.size });
    return slices.some(({ value: size }) => size > 0) ? slices.map((slice) => ({ ...slice, value: parts[slice.sourceIndexes[0] ?? 0]?.amount ?? 0 })) : [];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { pieSlices };
