import { Array, Number, Option, Order, pipe, Record, Schema, Struct } from 'effect';
import { calculateTypeScale, type UtopiaTypeConfig } from 'utopia-core';

// --- [MODELS] --------------------------------------------------------------------------

const Range = Schema.Struct(Struct.Record(['min', 'max'], Schema.Finite.check(Schema.isGreaterThan(0))));
const Ends = Schema.Struct(Struct.Record(['smallest', 'largest'], Schema.Finite));
class TypeScale extends Schema.Class<TypeScale, { readonly brand: unique symbol }>('TypeScale')({
    width: Range.check(Schema.makeFilter(({ min, max }) => min < max, { expected: 'min < max' })),
    size: Range,
    ratio: Range,
    range: Schema.Struct(Struct.Record(['negative', 'positive'], Schema.Natural)),
    relativeTo: Schema.Literals(['viewport', 'container', 'viewport-width'] as const satisfies readonly NonNullable<UtopiaTypeConfig['relativeTo']>[]),
    leading: Ends,
    tracking: Ends,
}) {
    get steps() {
        const { width, size, ratio, range, relativeTo, leading, tracking } = this;
        return pipe(
            calculateTypeScale({ minWidth: width.min, maxWidth: width.max, minFontSize: size.min, maxFontSize: size.max, minTypeScale: ratio.min, maxTypeScale: ratio.max, negativeSteps: range.negative, positiveSteps: range.positive, relativeTo }),
            Array.sortWith(Struct.get('step'), Order.Number),
            Array.map(({ step, minFontSize, maxFontSize, clamp, wcagViolation }) => {
                const along = Option.getOrElse(Number.divide(step + range.negative, range.negative + range.positive), () => 0);
                return { step, size: { min: minFontSize, max: maxFontSize }, clamp, ...Record.map({ leading, tracking }, ({ smallest, largest }) => smallest + (largest - smallest) * along), violation: Option.fromNullishOr(wcagViolation) };
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypeScale };
