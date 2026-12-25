import type { TransformAccessor, TransformValue } from '@tanstack/charts/transform';
import { Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const positiveAmount =
    <Row extends object>(value: TransformValue<Row, number | null | undefined>): TransformAccessor<Row, number> =>
    (row, context) => {
        const amount: unknown = Predicate.isFunction(value) ? value(row, context) : row[value];
        return Predicate.isNumber(amount) && Number.isFinite(amount) ? Math.max(0, amount) : 0;
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { positiveAmount };
