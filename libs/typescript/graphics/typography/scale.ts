import { Array, Number, Option, Order, pipe, Record, Schema, Struct } from 'effect';
import { calculateClamp, calculateTypeScale, type UtopiaTypeConfig } from 'utopia-core';

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Range = Schema.Struct(Struct.Record(['min', 'max'], Positive));
const ascending = Schema.makeFilter((points: readonly { readonly size: number }[]) => Array.window(points, 2).every(([below, above]) => below.size < above.size), { expected: 'point sizes in ascending order' });
class TypeScale extends Schema.Class<TypeScale, { readonly brand: unique symbol }>('TypeScale')({
    width: Range.check(Schema.makeFilter(({ min, max }) => min < max, { expected: 'min < max' })),
    size: Range,
    ratio: Schema.Struct(Struct.Record(['min', 'max'], Schema.Finite.check(Schema.isGreaterThan(1)))),
    range: Schema.Struct(Struct.Record(['negative', 'positive'], Schema.Natural)),
    relativeTo: Schema.optionalKey(Schema.Literals(['viewport', 'container', 'viewport-width'] as const satisfies readonly NonNullable<UtopiaTypeConfig['relativeTo']>[])),
    leading: Schema.NonEmptyArray(Schema.Struct({ size: Positive, ratio: Positive })).check(ascending),
    tracking: Schema.NonEmptyArray(Schema.Struct({ size: Positive, em: Schema.Finite })).check(ascending),
}) {
    steps() {
        const { width, size, ratio, range, relativeTo } = this;
        const viewport = { minWidth: width.min, maxWidth: width.max, ...(relativeTo === undefined ? {} : { relativeTo }) };
        const fluid = <P extends { readonly size: number }>(points: Array.NonEmptyReadonlyArray<P>, value: (point: P) => number, sizes: { readonly min: number; readonly max: number }) => {
            const ends = Record.map(sizes, (at) => {
                const held = Number.min(at, Array.lastNonEmpty(points).size);
                return Array.window(points, 2).reduce((reached, [below, above]) => (held < below.size ? reached : value(below) + ((value(above) - value(below)) * (held - below.size)) / (above.size - below.size)), value(Array.headNonEmpty(points)));
            });
            return { ...ends, clamp: calculateClamp({ ...viewport, minSize: ends.min * sizes.min, maxSize: ends.max * sizes.max }) };
        };
        return pipe(
            calculateTypeScale({ ...viewport, minFontSize: size.min, maxFontSize: size.max, minTypeScale: ratio.min, maxTypeScale: ratio.max, negativeSteps: range.negative, positiveSteps: range.positive }),
            Array.sortWith(Struct.get('step'), Order.Number),
            Array.map(({ step, minFontSize, maxFontSize, clamp, wcagViolation }) => {
                const sizes = { min: minFontSize, max: maxFontSize };
                return { step, size: sizes, clamp, leading: fluid(this.leading, Struct.get('ratio'), sizes), tracking: fluid(this.tracking, Struct.get('em'), sizes), violation: Option.fromNullishOr(wcagViolation) };
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TypeScale };
